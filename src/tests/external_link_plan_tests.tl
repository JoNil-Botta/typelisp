;; Pure plan goldens and fail-closed rejections; nothing here runs a tool.
(import native_link_manifest_types as n)
(import external_link_plan as plan)
(import external_link_plan_c as cplan)
(import external_link_plan_test_support as support)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)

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