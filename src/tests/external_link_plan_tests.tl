;; Pure plan goldens and fail-closed rejections; nothing here runs a tool.
(import native_link_manifest_types as n)
(import external_link_plan as plan)
(import external_link_plan_c as cplan)
(import external_link_plan_test_support as support)
(import native_link_manifest_builder as builder)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector String) as svec)

(include-bin
  plans-golden
  "../../tests/fixtures/external-link-plan/plans.expected")

(define (same-text? [text : (& t str)] [bytes : (& b (__tl_dyn-array u8))]) : bool
  (when (!= (string.string-length text) (array-length bytes)) (return false))
  (for [i (iterator.range 0 (array-length bytes))]
    (when
      (!= (cast (string.string-ref text i) : u8) (array-ref bytes i))
      (return false)))
  true)

(define (reason-of [result : (& r plan.ExternalPlanResult)]) : String
  (match result
    [(plan.ExternalRejected why) (plan.reason-name (& why.reason))]
    [(plan.ExternalPlanned _) "planned"]))

(define (expect-reason
  [result : plan.ExternalPlanResult]
  [want : (& w str)]
  [message : String]) : unit
  (let
    [actual : String (reason-of (& result))]
    (test.assert-true
      (string.eq (& actual) want)
      (str_cat.str-cat message " (got " actual ")"))))

(test
  external-link-plan-goldens
  (let
    [first : String (support.golden-plans)]
    (test.assert-true
      (same-text? (& first) (& plans-golden))
      "freestanding, archive, assembler and glibc/musl plans match their goldens")
    (test.assert-true
      (string.eq (& first) (& (support.golden-plans)))
      "rendering is deterministic")))

(test
  external-link-plan-c-profile-on-freestanding-path
  (expect-reason
    (plan.render
      (&
        (support.c-request
          false
          (n.StaticExecutable)
          (support.sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
          (support.no-tools)
          false)))
    "unsupported-profile"
    "a C-runtime profile is rejected by the freestanding adapter")
  (expect-reason
    (cplan.render (& (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")))
    "unsupported-profile"
    "the C adapter rejects the compiler-owned freestanding profile"))

(test
  external-link-plan-propagated-c-requirement-needs-c-profile
  (let
    [req : plan.ExternalLinkRequest
      (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")]
    (set!
      (array-ref req.input.manifest.events 2).payload
      (n.LibraryLookup "ssl"))
    (expect-reason
      (plan.render (& req))
      "unsupported-profile"
      "a wrapper's propagated library needs an explicit C profile")))

(test
  external-link-plan-unsealed-tools
  (let
    [unsealed : plan.ExternalLinkRequest
      (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")]
    [relative : plan.ExternalLinkRequest
      (support.freestanding-request (plan.GnuLd) "ld")]
    [helperless : plan.ExternalLinkRequest
      (support.c-request
        false
        (n.StaticExecutable)
        (support.sealed-tool (plan.GccDriver) "/usr/bin/gcc" 4)
        (support.no-tools)
        false)]
    (set! unsealed.tool.content (n.UnspecifiedContent))
    (expect-reason
      (plan.render (& unsealed))
      "unsealed-tool"
      "a tool without identity is rejected")
    (expect-reason
      (plan.render (& relative))
      "unsealed-tool"
      "PATH is never searched")
    (expect-reason
      (cplan.render (& helperless))
      "tool-mismatch"
      "a driver needs its bound linker")
    (expect-reason
      (plan.render
        (& (support.freestanding-request (plan.GnuAr) "/usr/bin/ar")))
      "tool-mismatch"
      "an archiver cannot link")
    (expect-reason
      (plan.render
        (& (support.freestanding-request (plan.GccDriver) "/usr/bin/gcc")))
      "tool-mismatch"
      "freestanding links never go through a C driver")))

(test
  external-link-plan-ambient-environment
  (let
    [names : (Array String 6)
      (array
        "PATH"
        "LD_LIBRARY_PATH"
        "LC_ALL"
        "GCC_EXEC_PREFIX"
        "COMPILER_PATH"
        "LIBRARY_PATH")]
    (for [i (iterator.range 0 6)]
      (let
        [req : plan.ExternalLinkRequest
          (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")]
        (set!
          (array-ref req.env 0)
          (plan.ExternalEnvRow (string.copy (& (array-ref names i))) "x"))
        (expect-reason
          (plan.render (& req))
          "ambient-environment"
          "ambient tool state is rejected")))
    (expect-reason
      (plan.render
        (& (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")))
      "planned"
      "an explicit non-ambient row is kept")))

(test
  external-link-plan-bindings-and-paths
  (let
    [missing : plan.ExternalLinkRequest
      (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")]
    [option-output : plan.ExternalLinkRequest
      (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")]
    [option-root : plan.ExternalLinkRequest
      (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")]
    (set! (array-ref missing.roots 0).root-id "elsewhere")
    (set! option-output.output "-shared")
    (set! (array-ref option-root.roots 0).host-path "-Lwork")
    (expect-reason
      (plan.render (& missing))
      "missing-root-binding"
      "every root needs a binding")
    (expect-reason
      (plan.render (& option-output))
      "invalid-output-path"
      "an output cannot read as an option")
    (expect-reason
      (plan.render (& option-root))
      "missing-root-binding"
      "a root cannot read as an option")))

(test
  external-link-plan-scopes
  (let
    [nested : plan.ExternalLinkRequest
      (support.c-request
        false
        (n.StaticExecutable)
        (support.sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
        (support.no-tools)
        true)]
    [unbalanced : plan.ExternalLinkRequest
      (support.freestanding-request (plan.GnuLd) "/usr/bin/ld")]
    ;; Turn the wrapper group's end into a library so the default-library
    ;; group opens inside it.
    [wrapper-end : i64 -1]
    (for [i (iterator.range 0 (array-length (& nested.input.manifest.events)))]
      (match (& (array-ref nested.input.manifest.events i).payload)
        [(n.EndGroup id) (when (= id (cast 7 : u64)) (set! wrapper-end i))]
        [_ unit]))
    (set!
      (array-ref nested.input.manifest.events wrapper-end).payload
      (n.LibraryLookup "z"))
    (set!
      (array-ref unbalanced.input.manifest.events 5).payload
      (n.LibraryLookup "z"))
    (test.assert-true
      (not (string.eq (& (reason-of (& (cplan.render (& nested))))) "planned"))
      "nested or unbalanced groups never render")
    (expect-reason
      (plan.render (& unbalanced))
      "unsupported-profile"
      "freestanding never takes library lookups")))

(test
  external-link-plan-external-arguments
  (let
    [req : plan.ExternalLinkRequest
      (support.c-request
        false
        (n.StaticExecutable)
        (support.sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
        (support.no-tools)
        true)]
    (set!
      (array-ref req.input.manifest.events 7).payload
      (n.ExternalArgument (n.ExternalCompatibilityArg "@response.txt")))
    (set! req.input.manifest.reproducibility (n.ExplicitExternalCompatibility))
    (expect-reason
      (cplan.render (& req))
      "unsafe-argument"
      "response files are never expanded")))

(test
  external-link-plan-one-profile-per-mode
  (let
    [req : plan.ExternalLinkRequest
      (support.c-request
        false
        (n.StaticExecutable)
        (support.sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
        (support.no-tools)
        false)]
    [archive : plan.ExternalLinkRequest
      (support.archive-request (plan.GnuAr) "/usr/bin/ar")]
    (set! req.input.profile.outputs (__tl_make-array n.NativeOutputKind 2))
    (set! (array-ref req.input.profile.outputs 0) (n.StaticExecutable))
    (set! (array-ref req.input.profile.outputs 1) (n.PieExecutable))
    (test.assert-true
      (not (string.eq (& (reason-of (& (cplan.render (& req))))) "planned"))
      "a profile covering several modes is never merged into one plan")
    (set!
      (array-ref archive.input.manifest.events 0).payload
      (n.BeginGroup (cast 1 : u64)))
    (test.assert-true
      (not (string.eq (& (reason-of (& (cplan.render (& archive))))) "planned"))
      "link requirements are never archive members")))

(test
  external-link-plan-profile-tool-rows
  (let
    [planned : plan.ExternalPlanResult
      (cplan.render
        (&
          (support.c-request
            false
            (n.DynamicExecutable)
            (support.sealed-tool (plan.GccDriver) "/usr/bin/gcc" 4)
            (support.one-tool
              (support.sealed-tool (plan.GnuLd) "/usr/bin/ld.bfd" 1))
            false)))]
    (match (& planned)
      [(plan.ExternalPlanned step)
        (test.assert-true
          (any? [i (iterator.range 0 step.input-count)]
            (and
              (string.eq (& (array-ref step.inputs i).root-id) "tools")
              (string.eq (& (array-ref step.inputs i).relative) "ld.bfd")
              (= (array-ref step.inputs i).size 1)))
          "the profile's linker row is revalidated beneath its bound root")]
      [_ (test.assert-true false "non-PIE dynamic plan expected")])
    (expect-reason
      (cplan.render
        (&
          (support.c-request
            false
            (n.DynamicExecutable)
            (support.sealed-tool (plan.GccDriver) "/usr/bin/gcc" 4)
            (support.one-tool
              (support.sealed-tool (plan.GnuLd) "/usr/bin/ld" 1))
            false)))
      "tool-mismatch"
      "a linker other than the profile's sealed file is rejected")
    (expect-reason
      (cplan.render
        (&
          (support.c-request
            false
            (n.DynamicExecutable)
            (support.sealed-tool (plan.GccDriver) "/usr/bin/gcc" 9)
            (support.one-tool
              (support.sealed-tool (plan.GnuLd) "/usr/bin/ld.bfd" 1))
            false)))
      "tool-mismatch"
      "a driver whose identity differs from the profile row is rejected")))

;; The direct-ld argv one required hardening row renders.
(define (hardening-argv [feature : n.HardeningFeature] [helper : (& str)]) : String
  (let
    [step : plan.ExternalStep
      (plan.new-step
        (plan.LinkerTool)
        (&
          (plan.ExternalToolBinding
            (plan.GnuLd)
            "/usr/bin/ld"
            (n.UnspecifiedContent)))
        (& (__tl_make-array plan.ExternalToolBinding 0))
        (& (__tl_make-array plan.ExternalEnvRow 0))
        (& (__tl_make-array n.NativeRootBinding 0))
        0
        "")]
    [text : String ""]
    (match (plan.hardening!
      (&mut step)
      (&
        (n.HardeningRow
          feature
          (n.Required)
          "typelisp.native-link.hardening.v1"
          (string.copy helper)))
      (& (n.PieExecutable))
      0)
      [(ExternalFine)
        (for [i (iterator.range 0 (svec.len (& step.argv)))]
          (set! text (str_cat.str-cat text " " (svec.get (& step.argv) i ""))))]
      [(ExternalReject _) (set! text "rejected")])
    text))

(test
  external-link-elf-hardening-contracts-render-their-z-rows
  (test.assert-true
    (string.eq
      (& (hardening-argv (n.Relro) n.elf-full-relro-contract))
      " -z relro -z now")
    "full RELRO renders -z relro -z now")
  (test.assert-true
    (string.eq
      (& (hardening-argv (n.Relro) n.elf-hardening-contract))
      " -z relro")
    "RELRO renders -z relro")
  (test.assert-true
    (string.eq
      (& (hardening-argv (n.NonExecutableStack) n.elf-hardening-contract))
      " -z noexecstack")
    "a non-executable stack renders -z noexecstack"))

;; `input` with an as-needed runtime row `libgcc_s.so.1` (root `gcc`) before
;; its end files, in both the profile schedule and the manifest.
(define (with-as-needed-runtime [input : n.NativeLinkSemanticInput]) : n.NativeLinkSemanticInput
  (let
    [profile : n.NativeToolchainProfile (clone.deep input.profile)]
    [origin : n.NativeLinkProvenance
      (n.ProfileRowOrigin (clone.deep profile.id) "runtime" (cast 0 : u64))]
    [path : n.NativePathRef
      (n.NativePathRef
        "gcc"
        "libgcc_s.so.1"
        (n.SharedObjectFile)
        (n.ExactContent (support.identity 5)))]
    [files : i64 (array-length (& profile.files))]
    [inputs : (__tl_dyn-array n.ProfileInput)
      (__tl_make-array n.ProfileInput (+ files 1))]
    [all-files : (__tl_dyn-array n.ProfileFile)
      (__tl_make-array n.ProfileFile (+ files 1))]
    [next : i64 0]
    [events : builder.NativeEventBuilder (builder.event-builder 64)]
    [placed : bool false]
    (for [i (iterator.range 0 files)]
      (set! (array-ref all-files i) (clone.deep (array-ref profile.files i))))
    (set!
      (array-ref all-files files)
      (n.ProfileFile "libgcc-s" (clone.deep path)))
    (for [i (iterator.range 0 files)]
      (when
        (and
          (not placed)
          (match (array-ref profile.inputs i).position
            [(n.EndInput) true]
            [_ false]))
        (set!
          (array-ref inputs next)
          (n.ProfileInput (n.RuntimeInput) "libgcc-s" true (clone.deep origin)))
        (set! next (+ next 1))
        (set! placed true))
      (set! (array-ref inputs next) (clone.deep (array-ref profile.inputs i)))
      (set! next (+ next 1)))
    (set! profile.files all-files)
    (set! profile.inputs inputs)
    (set! placed false)
    (for [i (iterator.range 0 (array-length (& input.manifest.events)))]
      (let
        [event : (& input n.NativeLinkEvent)
          (& (array-ref input.manifest.events i))]
        (when
          (and
            (not placed)
            (match (& event.payload)
              [(n.ProfileFileInput (n.EndInput) _ _) true]
              [_ false]))
          (builder.append!
            (&mut events)
            (clone.deep origin)
            (n.ProfileFileInput (n.RuntimeInput) (clone.deep path) true))
          (set! placed true))
        (builder.append!
          (&mut events)
          (clone.deep event.provenance)
          (clone.deep event.payload))))
    (support.finish events profile (n.PieExecutable) (support.c-roots))))

(test
  external-link-plan-as-needed-profile-input-renders-its-state
  (let
    [input : n.NativeLinkSemanticInput
      (with-as-needed-runtime
        (support.c-input
          false
          (n.PieExecutable)
          (& (support.fake-seals (n.ExactContent (support.identity 5))))
          (support.no-profile-tools)
          false))]
    [text : String
      (support.result-text
        (&
          (cplan.render
            (&
              (support.request
                input
                (support.fake-c-bindings)
                (support.sealed-tool (plan.GnuLd) "/usr/bin/ld" 1)
                (support.no-tools)
                (support.no-env)
                "/private/work/app")))))]
    (test.assert-true
      (string.contains
        (& text)
        "arg --as-needed\narg /sysroot/gcc/libgcc_s.so.1\narg --no-as-needed\n")
      (str_cat.str-cat
        "an as-needed row is bracketed:\n"
        (string.copy (& text))))))