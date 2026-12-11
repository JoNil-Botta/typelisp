;; Supplied freestanding and C-runtime fixtures for the external plan tests.
;; The C profiles stand in for #7510 imports: one profile per output mode,
;; startup/end files under explicit logical roots, no discovery.
(import native_link_manifest_types as n)
(import toolchain_profile_revalidate as rv)
(import compiler_abort as abort)
(import native_link_manifest_profiles as profiles)
(import native_link_manifest_builder as builder)
(import native_link_manifest_core as core)
(import external_link_plan as plan)
(import external_link_plan_c as cplan)
(import external_link_plan_exec as exec)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (identity [seed : i64]) : n.ContentIdentity
  (let
    [bytes : (Array u8 32) (make-array u8 32)]
    (for [i (iterator.range 0 32)]
      (set! (array-ref bytes i) (cast (% (+ seed i) 256) : u8)))
    (n.ContentIdentity (cast 1 : u32) bytes)))

(define (sealed-tool
  [flavor : plan.ExternalToolFlavor]
  [path : (& path str)]
  [seed : i64]) : plan.ExternalToolBinding
  (plan.ExternalToolBinding
    flavor
    (string.copy path)
    (n.ExactContent (identity seed))))

(define (no-tools) : (__tl_dyn-array plan.ExternalToolBinding)
  (__tl_make-array plan.ExternalToolBinding 0))

(define (no-env) : (__tl_dyn-array plan.ExternalEnvRow)
  (__tl_make-array plan.ExternalEnvRow 0))

(define (binding [id : (& id str)] [host : (& host str)]) : n.NativeRootBinding
  (n.NativeRootBinding (string.copy id) (string.copy host)))

(define (input
  [kind : n.NativeFileKind]
  [relative : (& r str)]
  [seals : (& s Seals)]) : n.NativeEventPayload
  (n.FileInput
    (n.NativePathRef
      "work"
      (string.copy relative)
      kind
      (seal-of seals "work" relative))))

(defstruct Seal
  (root String)
  (relative String)
  (content n.ExpectedContent))

;: Expected identities by logical root and relative path; host fixtures seal
;: the files they observed, fakes use one fallback identity.
(defstruct Seals
  (rows (__tl_dyn-array Seal))
  (fallback n.ExpectedContent))

(define (fake-seals [content : n.ExpectedContent]) : Seals
  (Seals (__tl_make-array Seal 0) content))

(define (seal-of
  [seals : (& s Seals)]
  [root : (& r str)]
  [relative : (& l str)]) : n.ExpectedContent
  (for [i (iterator.range 0 (array-length (& seals.rows)))]
    (when
      (and
        (string.eq root (& (array-ref seals.rows i).root))
        (string.eq relative (& (array-ref seals.rows i).relative)))
      (return (clone.deep (array-ref seals.rows i).content))))
  (clone.deep seals.fallback))

(define (origin [i : i64]) : n.NativeLinkProvenance
  (n.CommandLineOrigin (cast i : u64)))

(define (work-roots) : (__tl_dyn-array n.LogicalRoot)
  (__tl_make-array (n.LogicalRoot "work" (n.UnspecifiedContent))))

(define (finish
  [events : builder.NativeEventBuilder]
  [profile : n.NativeToolchainProfile]
  [output : n.NativeOutputKind]
  [roots : (__tl_dyn-array n.LogicalRoot)]) : n.NativeLinkSemanticInput
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    (match (builder.finish
      events
      (& profile)
      output
      "test.app"
      roots
      (n.HermeticInputs)
      (& limits))
      [(builder.BuiltManifest manifest)
        (n.NativeLinkSemanticInput manifest profile)]
      [(builder.BuildRejected _)
        (abort.compiler-abort
          "external_link_plan_test_support.finish: fixture manifest rejected by the builder\n")])))

;: `main.o`, then one dependency group holding `dep.a`, `util.a` and `dep.a`
;: again; the duplicate must survive in place.
(define (freestanding-input [seals : (& s Seals)]) : n.NativeLinkSemanticInput
  (let
    [profile : n.NativeToolchainProfile
      (profiles.freestanding-profile (n.LinuxX86_64))]
    [output : n.NativeOutputKind (n.FreestandingStaticExecutable)]
    [limits : core.NativeLinkLimits (core.default-limits)]
    [events : builder.NativeEventBuilder (builder.event-builder 32)]
    (builder.append!
      (&mut events)
      (origin 0)
      (input (n.ObjectFile) "main.o" seals))
    (builder.append! (&mut events) (origin 1) (n.BeginGroup (cast 1 : u64)))
    (builder.append!
      (&mut events)
      (origin 2)
      (input (n.StaticArchiveFile) "dep.a" seals))
    (builder.append!
      (&mut events)
      (origin 3)
      (input (n.StaticArchiveFile) "util.a" seals))
    (builder.append!
      (&mut events)
      (origin 4)
      (input (n.StaticArchiveFile) "dep.a" seals))
    (builder.append! (&mut events) (origin 5) (n.EndGroup (cast 1 : u64)))
    (builder.append-controls-with-section-gc!
      (&mut events)
      (& profile)
      (& output)
      (n.CollectUnusedSections)
      (builder.ExplicitSectionGcOrigin (origin 6))
      (& limits))
    (finish events profile output (work-roots))))

(define (archive-input [members : i64]) : n.NativeLinkSemanticInput
  (let
    [profile : n.NativeToolchainProfile
      (profiles.freestanding-profile (n.LinuxX86_64))]
    [output : n.NativeOutputKind (n.StaticArchive)]
    [limits : core.NativeLinkLimits (core.default-limits)]
    [events : builder.NativeEventBuilder (builder.event-builder 32)]
    (for [i (iterator.range 0 members)]
      (builder.append!
        (&mut events)
        (origin i)
        (input
          (n.ObjectFile)
          (if (= i 0)
            "answer.o"
            "helper.o")
          (& (fake-seals (n.UnspecifiedContent))))))
    (builder.append-profile-controls!
      (&mut events)
      (& profile)
      (& output)
      (& limits))
    (finish events profile output (work-roots))))

(define (request
  [input : n.NativeLinkSemanticInput]
  [roots : (__tl_dyn-array n.NativeRootBinding)]
  [tool : plan.ExternalToolBinding]
  [helpers : (__tl_dyn-array plan.ExternalToolBinding)]
  [env : (__tl_dyn-array plan.ExternalEnvRow)]
  [output : (& output str)]) : plan.ExternalLinkRequest
  (plan.ExternalLinkRequest input roots tool helpers env (string.copy output)))

(define (work-binding [host : (& host str)]) : (__tl_dyn-array
    n.NativeRootBinding)
  (__tl_make-array (binding "work" host)))

;; ---- C-runtime profiles ------------------------------------------------
(defstruct CFile
  (id String)
  (root String)
  (relative String)
  (position n.InputPosition))

(define (c-files [output : (& o n.NativeOutputKind)]) : (__tl_dyn-array CFile)
  (let
    [executable : bool
      (match output
        [(n.ElfSharedObject) false]
        [_ true])]
    [files : (__tl_dyn-array CFile)
      (__tl_make-array
        CFile
        (if executable
          5
          4))]
    [at : i64 0]
    (when
      executable
      (set!
        (array-ref files 0)
        (CFile
          "crt1"
          "crt"
          (match output
            [(or (n.StaticExecutable) (n.DynamicExecutable)) "crt1.o"]
            [(n.StaticPieExecutable) "rcrt1.o"]
            [_ "Scrt1.o"])
          (n.StartupInput)))
      (set! at 1))
    (set! (array-ref files at) (CFile "crti" "crt" "crti.o" (n.StartupInput)))
    (set!
      (array-ref files (+ at 1))
      (CFile
        "crtbegin"
        "gcc"
        (match output
          [(n.StaticExecutable) "crtbeginT.o"]
          [(n.DynamicExecutable) "crtbegin.o"]
          [_ "crtbeginS.o"])
        (n.StartupInput)))
    (set!
      (array-ref files (+ at 2))
      (CFile
        "crtend"
        "gcc"
        (match output
          [(or (n.StaticExecutable) (n.DynamicExecutable)) "crtend.o"]
          [_ "crtendS.o"])
        (n.EndInput)))
    (set! (array-ref files (+ at 3)) (CFile "crtn" "crt" "crtn.o" (n.EndInput)))
    files))

;: One sealed profile for exactly `output`; `seals` names each file's identity
;: and `tools` its tool rows. The non-PIE dynamic profile also declares default
;: search roots, as an imported profile does.
(define (c-profile
  [musl : bool]
  [output : n.NativeOutputKind]
  [seals : (& s Seals)]
  [tools : (__tl_dyn-array n.ProfileTool)]) : n.NativeToolchainProfile
  (let
    [profile : n.NativeToolchainProfile
      (profiles.freestanding-profile (n.LinuxX86_64))]
    [files : (__tl_dyn-array CFile) (c-files (& output))]
    [count : i64 (array-length (& files))]
    [executable : bool
      (match output
        [(n.ElfSharedObject) false]
        [_ true])]
    (set!
      profile.id
      (if musl
        "test.musl-c.v1"
        "test.glibc-c.v1"))
    (set!
      profile.runtime
      (if musl
        (n.MuslRuntime)
        (n.GlibcRuntime)))
    (set!
      profile.target-triple
      (if musl
        "x86_64-unknown-linux-musl"
        "x86_64-unknown-linux-gnu"))
    (set!
      profile.runtime-floor
      (n.RuntimeVersion (cast 1 : u32) (cast 2 : u32) (cast 0 : u32)))
    (set!
      (array-ref profile.runtime-identities 0)
      (if musl
        "typelisp.musl-runtime.v1"
        "typelisp.glibc-runtime.v1"))
    (set! profile.outputs (__tl_make-array n.NativeOutputKind 1))
    (set! (array-ref profile.outputs 0) (clone.deep output))
    (set!
      profile.entry
      (if executable
        (n.RuntimeEntry "_start")
        (n.NoEntry)))
    (set! profile.startup (n.ProfileStartup))
    (set!
      profile.interpreter
      (match output
        [(or (n.PieExecutable) (n.DynamicExecutable))
          (n.ExplicitInterpreter
            (n.NativePathRef
              "loader"
              (if musl
                "lib64/ld-musl-x86_64.so.1"
                "lib64/ld-linux-x86-64.so.2")
              (n.SharedObjectFile)
              (n.UnspecifiedContent)))]
        [_ (n.NoInterpreter)]))
    (set!
      profile.roots
      (__tl_make-array
        (n.LogicalRoot "crt" (n.UnspecifiedContent))
        (n.LogicalRoot "gcc" (n.UnspecifiedContent))
        (n.LogicalRoot "loader" (n.UnspecifiedContent))
        (n.LogicalRoot "tools" (n.UnspecifiedContent))))
    (set! profile.tools tools)
    (match output
      [(n.DynamicExecutable)
        (set!
          profile.search-roots
          (__tl_make-array
            (n.ProfileSearchRoot "crt" "")
            (n.ProfileSearchRoot "gcc" "plugin")))]
      [_ unit])
    (set! profile.files (__tl_make-array n.ProfileFile count))
    (set! profile.inputs (__tl_make-array n.ProfileInput count))
    (for [i (iterator.range 0 count)]
      (let
        [file : (& files CFile) (& (array-ref files i))]
        (set!
          (array-ref profile.files i)
          (n.ProfileFile
            (string.copy (& file.id))
            (n.NativePathRef
              (string.copy (& file.root))
              (string.copy (& file.relative))
              (n.ObjectFile)
              (seal-of seals (& file.root) (& file.relative)))))
        (set!
          (array-ref profile.inputs i)
          (n.ProfileInput
            (clone.deep file.position)
            (string.copy (& file.id))
            false
            (n.ProfileRowOrigin (clone.deep profile.id) "crt" (cast i : u64))))))
    (for [i (iterator.range 0 (array-length (& profile.capabilities)))]
      (let
        [row (&mut (array-ref profile.capabilities i))]
        [enable : bool
          (match row.kind
            [(or (n.LibrarySearch) (n.DefaultLibraries) (n.ExternalArguments)
                 (n.SharedInputs) (n.Groups) (n.StaticDynamicPreference)
                 (n.Unwind) (n.Constructors) (n.Tls))
              true]
            [(n.OutputStatic)
              (match output
                [(n.StaticExecutable) true]
                [_ false])]
            [(n.OutputStaticPie)
              (match output
                [(n.StaticPieExecutable) true]
                [_ false])]
            [(n.OutputPie)
              (match output
                [(n.PieExecutable) true]
                [_ false])]
            [(n.OutputDynamic)
              (match output
                [(n.DynamicExecutable) true]
                [_ false])]
            [(n.OutputElfDso)
              (match output
                [(n.ElfSharedObject) true]
                [_ false])]
            [_ false])]
        (when
          enable
          (set! (deref row).support (n.Supported (n.Implemented)))
          (set! (deref row).helper-id "typelisp.runtime.v1"))
        (match row.kind
          [(n.OutputFreestandingStatic)
            (set!
              (deref row).support
              (n.Unsupported (n.CompilerFreestandingOnly)))
            (set! (deref row).helper-id "")]
          [_ unit])))
    profile))

(define (c-roots) : (__tl_dyn-array n.LogicalRoot)
  (__tl_make-array
    (n.LogicalRoot "work" (n.UnspecifiedContent))
    (n.LogicalRoot "libs" (n.UnspecifiedContent))))

;: Startup files, `main.o`, a C-wrapper dependency group of two mutually
;: referencing vendored archives plus a propagated system library, the
;: default C libraries, then the end files.
(define (c-input
  [musl : bool]
  [output : n.NativeOutputKind]
  [seals : (& s Seals)]
  [tools : (__tl_dyn-array n.ProfileTool)]
  [wrapper : bool]) : n.NativeLinkSemanticInput
  (let
    [profile : n.NativeToolchainProfile
      (c-profile musl (clone.deep output) seals tools)]
    [limits : core.NativeLinkLimits (core.default-limits)]
    [events : builder.NativeEventBuilder (builder.event-builder 64)]
    [static : bool
      (match output
        [(or (n.StaticExecutable) (n.StaticPieExecutable)) true]
        [_ false])]
    (for [i (iterator.range 0 (array-length (& profile.inputs)))]
      (match (array-ref profile.inputs i).position
        [(n.StartupInput)
          (builder.append!
            (&mut events)
            (n.ProfileRowOrigin
              (clone.deep profile.id)
              "startup"
              (cast i : u64))
            (n.ProfileFileInput
              (n.StartupInput)
              (clone.deep (array-ref profile.files i).path)
              (array-ref profile.inputs i).as-needed))]
        [_ unit]))
    (builder.append!
      (&mut events)
      (origin 0)
      (input (n.ObjectFile) "main.o" seals))
    (when
      wrapper
      (builder.append! (&mut events) (origin 1) (n.SearchRoot "libs"))
      (builder.append! (&mut events) (origin 2) (n.BeginGroup (cast 7 : u64)))
      (builder.append!
        (&mut events)
        (origin 3)
        (input (n.StaticArchiveFile) "libping.a" seals))
      (builder.append!
        (&mut events)
        (origin 4)
        (input (n.StaticArchiveFile) "libpong.a" seals))
      (builder.append! (&mut events) (origin 5) (n.LibraryLookup "m"))
      (builder.append! (&mut events) (origin 6) (n.EndGroup (cast 7 : u64))))
    (builder.append!
      (&mut events)
      (n.ProfileRowOrigin (clone.deep profile.id) "search" (cast 0 : u64))
      (n.SearchRoot "gcc"))
    (builder.append!
      (&mut events)
      (n.ProfileRowOrigin (clone.deep profile.id) "search" (cast 1 : u64))
      (n.SearchRoot "crt"))
    (when
      static
      (builder.append! (&mut events) (origin 7) (n.BeginGroup (cast 8 : u64))))
    (builder.append!
      (&mut events)
      (n.ProfileRowOrigin (clone.deep profile.id) "default" (cast 0 : u64))
      (n.DefaultLibrary (n.InsertDefaultLibrary) "gcc"))
    (when
      static
      (builder.append!
        (&mut events)
        (n.ProfileRowOrigin (clone.deep profile.id) "default" (cast 1 : u64))
        (n.DefaultLibrary (n.InsertDefaultLibrary) "gcc_eh")))
    (builder.append!
      (&mut events)
      (n.ProfileRowOrigin (clone.deep profile.id) "default" (cast 2 : u64))
      (n.DefaultLibrary (n.InsertDefaultLibrary) "c"))
    (when
      static
      (builder.append! (&mut events) (origin 8) (n.EndGroup (cast 8 : u64))))
    (for [i (iterator.range 0 (array-length (& profile.inputs)))]
      (match (array-ref profile.inputs i).position
        [(n.EndInput)
          (builder.append!
            (&mut events)
            (n.ProfileRowOrigin (clone.deep profile.id) "end" (cast i : u64))
            (n.ProfileFileInput
              (n.EndInput)
              (clone.deep (array-ref profile.files i).path)
              (array-ref profile.inputs i).as-needed))]
        [_ unit]))
    (match output
      [(n.ElfSharedObject)
        (builder.append!
          (&mut events)
          (origin 9)
          (n.Control (n.SonameControl "libping.so.1")))]
      [_ unit])
    (builder.append-profile-controls!
      (&mut events)
      (& profile)
      (& output)
      (& limits))
    (finish events profile output (c-roots))))

;: Root bindings for the C fixtures; `loader` is the runtime interpreter
;: directory, the others are host build paths.
(define (c-bindings
  [work : (& w str)]
  [crt : (& c str)]
  [gcc : (& g str)]
  [loader : (& l str)]) : (__tl_dyn-array n.NativeRootBinding)
  (__tl_make-array
    (binding "work" work)
    (binding "libs" work)
    (binding "crt" crt)
    (binding "gcc" gcc)
    (binding "loader" loader)
    (binding "tools" "/usr/bin")))

;: First validation diagnostic, for fixture failures.
(define (validation-text [input : (& i n.NativeLinkSemanticInput)]) : String
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    [v : core.NativeLinkValidation (core.validate input (& limits))]
    (if (or v.ok (= v.count 0))
      "ok"
      (str_cat.str-cat
        (string.copy (& (array-ref v.diagnostics 0).field))
        ": "
        (string.copy (& (array-ref v.diagnostics 0).detail))))))

(define (fake-c-bindings) : (__tl_dyn-array n.NativeRootBinding)
  (c-bindings "/private/work" "/sysroot/lib" "/sysroot/gcc" "/lib64"))

(define (no-profile-tools) : (__tl_dyn-array n.ProfileTool)
  (__tl_make-array n.ProfileTool 0))

;: GCC and the real `ld.bfd` beneath the `tools` root.
(define (fake-profile-tools) : (__tl_dyn-array n.ProfileTool)
  (__tl_make-array
    (n.ProfileTool
      "gcc"
      (n.DriverRole)
      "tools"
      "gcc"
      (cast 4 : u64)
      (identity 4))
    (n.ProfileTool
      "ld"
      (n.LinkerRole)
      "tools"
      "ld.bfd"
      (cast 1 : u64)
      (identity 1))))

(define (c-request
  [musl : bool]
  [output : n.NativeOutputKind]
  [tool : plan.ExternalToolBinding]
  [helpers : (__tl_dyn-array plan.ExternalToolBinding)]
  [wrapper : bool]) : plan.ExternalLinkRequest
  (request
    (c-input
      musl
      (clone.deep output)
      (& (fake-seals (n.ExactContent (identity 5))))
      (match output
        [(n.DynamicExecutable) (fake-profile-tools)]
        [_ (no-profile-tools)])
      wrapper)
    (fake-c-bindings)
    tool
    helpers
    (no-env)
    "/private/work/app"))

(define (one-tool [tool : plan.ExternalToolBinding]) : (__tl_dyn-array
    plan.ExternalToolBinding)
  (__tl_make-array tool))

(define (freestanding-request
  [flavor : plan.ExternalToolFlavor]
  [path : (& p str)]) : plan.ExternalLinkRequest
  (let
    [env : (__tl_dyn-array plan.ExternalEnvRow)
      (__tl_make-array plan.ExternalEnvRow 1)]
    (set! (array-ref env 0) (plan.ExternalEnvRow "TZ" "UTC"))
    (request
      (freestanding-input (& (fake-seals (n.ExactContent (identity 9)))))
      (work-binding "/private/work")
      (sealed-tool flavor path 1)
      (no-tools)
      env
      "/private/work/app")))

(define (archive-request [flavor : plan.ExternalToolFlavor] [path : (& p str)]) : plan.ExternalLinkRequest
  (request
    (archive-input 2)
    (work-binding "/private/work")
    (sealed-tool flavor path 2)
    (no-tools)
    (no-env)
    "/private/work/libdep.a"))

(define (content-text [content : (& content n.ExpectedContent)]) : String
  (match content
    [(n.UnspecifiedContent) "unspecified"]
    [(n.ExactContent identity)
      (let
        [hex : String "0123456789abcdef"]
        [out : String "sha256:"]
        (for [i (iterator.range 0 32)]
          (let
            [b : i64 (cast (array-ref identity.sha256 i) : i64)]
            (set!
              out
              (str_cat.str-cat
                out
                (string.substring (& hex) (/ b 16) 1)
                (string.substring (& hex) (% b 16) 1)))))
        out)]))

(define (shape-text [shape : (& shape rv.FileShape)]) : String
  (match shape
    [(rv.ElfFile) "elf"]
    [(rv.ArchiveFile) "archive"]
    [(rv.AnyFile) "file"]
    [(rv.DirectoryNode) "directory"]))

;: Deterministic text for goldens; never executed.
(define (step-text [step : (& t plan.ExternalStep)]) : String
  (let
    [out : String
      (str_cat.str-cat
        "tool "
        (plan.flavor-name (& step.tool.flavor))
        " "
        (string.copy (& step.tool.host-path))
        " "
        (content-text (& step.tool.content))
        "\n")]
    (for [i (iterator.range 0 (array-length (& step.helpers)))]
      (let
        [helper : (& t plan.ExternalToolBinding) (& (array-ref step.helpers i))]
        (set!
          out
          (str_cat.str-cat
            out
            "helper "
            (plan.flavor-name (& helper.flavor))
            " "
            (string.copy (& helper.host-path))
            " "
            (content-text (& helper.content))
            "\n"))))
    (for [i (iterator.range 0 (array-length (& step.env)))]
      (set!
        out
        (str_cat.str-cat
          out
          "env "
          (string.copy (& (array-ref step.env i).name))
          "="
          (string.copy (& (array-ref step.env i).value))
          "\n")))
    (for [i (iterator.range 0 (svec.len (& step.argv)))]
      (set! out (str_cat.str-cat out "arg " (svec.get (& step.argv) i "") "\n")))
    (for [i (iterator.range 0 step.input-count)]
      (let
        [check : (& t rv.ToolchainFileSeal) (& (array-ref step.inputs i))]
        (set!
          out
          (str_cat.str-cat
            out
            "check "
            (shape-text (& check.shape))
            " "
            (tuple-ref (plan.root-host (& step.roots) (& check.root-id)) 1)
            " "
            (string.copy (& check.relative))
            " "
            (content-text (& check.content))
            "\n"))))
    (str_cat.str-cat out "output " (string.copy (& step.output)) "\n")))

(define (result-text [result : (& result plan.ExternalPlanResult)]) : String
  (match result
    [(plan.ExternalPlanned step) (step-text step)]
    [(plan.ExternalRejected why) (plan.rejection-text why)]))

;; Plans run only from the conformance suite; the build spawns through
;; `exec.freestanding-command`.
(defenum ExternalRun
  (ExternalRan process.ProcessOutput)
  (ExternalNotRun String)
  (ExternalSpawnFailed String))

;: Verify, then spawn. A stale binding returns `ExternalNotRun` with zero spawns.
(define (run [step : (& s plan.ExternalStep)]) : ExternalRun
  (match (exec.verify step)
    [(exec.ExternalStale why) (return (ExternalNotRun why))]
    [_ unit])
  (match (process.output (exec.command step))
    [(OkProcessOutput output) (ExternalRan output)]
    [(ErrProcessOutput error)
      (ExternalSpawnFailed (process.error-message error))]))

(define (assemble-text [flavor : plan.ExternalToolFlavor] [path : (& p str)]) : String
  (let
    [result : plan.ExternalPlanResult
      (cplan.render-assemble
        (& (sealed-tool flavor path 3))
        (& (work-binding "/private/work"))
        (&
          (n.NativePathRef
            "work"
            "start.s"
            (n.RuntimeFile)
            (n.UnspecifiedContent)))
        (& (no-env))
        "/private/work/start.o")]
    (result-text (& result))))

;: Every golden plan, in order, separated by `---` lines.
(define (golden-plans) : String
  (let
    [texts : (Array String 14)
      (array
        (result-text
          (&
            (plan.render (& (freestanding-request (plan.GnuLd) "/usr/bin/ld")))))
        (result-text
          (&
            (plan.render
              (& (freestanding-request (plan.LldElf) "/usr/bin/ld.lld")))))
        (result-text
          (& (cplan.render (& (archive-request (plan.GnuAr) "/usr/bin/ar")))))
        (result-text
          (&
            (cplan.render
              (& (archive-request (plan.LlvmAr) "/usr/bin/llvm-ar")))))
        (assemble-text (plan.GnuAs) "/usr/bin/as")
        (assemble-text (plan.LlvmMc) "/usr/bin/llvm-mc")
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  false
                  (n.StaticExecutable)
                  (sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
                  (no-tools)
                  true)))))
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  false
                  (n.StaticExecutable)
                  (sealed-tool (plan.GccDriver) "/usr/bin/gcc" 4)
                  (one-tool (sealed-tool (plan.GnuLd) "/usr/bin/ld" 1))
                  true)))))
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  false
                  (n.StaticPieExecutable)
                  (sealed-tool (plan.LldElf) "/usr/bin/ld.lld" 6)
                  (no-tools)
                  false)))))
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  false
                  (n.PieExecutable)
                  (sealed-tool (plan.ClangDriver) "/usr/bin/clang" 7)
                  (one-tool (sealed-tool (plan.LldElf) "/usr/bin/ld.lld" 6))
                  true)))))
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  false
                  (n.ElfSharedObject)
                  (sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
                  (no-tools)
                  false)))))
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  true
                  (n.StaticExecutable)
                  (sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
                  (no-tools)
                  true)))))
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  true
                  (n.PieExecutable)
                  (sealed-tool (plan.GccDriver) "/usr/bin/gcc" 4)
                  (one-tool (sealed-tool (plan.GnuLd) "/usr/bin/ld" 1))
                  false)))))
        (result-text
          (&
            (cplan.render
              (&
                (c-request
                  false
                  (n.DynamicExecutable)
                  (sealed-tool (plan.GccDriver) "/usr/bin/gcc" 4)
                  (one-tool (sealed-tool (plan.GnuLd) "/usr/bin/ld.bfd" 1))
                  true))))))]
    [out : String ""]
    (for [i (iterator.range 0 14)]
      (set!
        out
        (str_cat.str-cat out (string.copy (& (array-ref texts i))) "---\n")))
    out))