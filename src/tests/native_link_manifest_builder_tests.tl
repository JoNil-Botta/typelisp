(import native_link_manifest_types as n)
(import native_link_manifest_builder as builder)
(import native_link_manifest_budget as budget)
(import native_link_manifest_codec as codec)
(import native_link_manifest_dependencies as dependencies)
(import native_link_manifest_core as core)
(import native_link_manifest_records as records)
(import tests.native_link_manifest_test_support as support)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(define (path [kind : n.NativeFileKind] [relative : String]) : n.NativePathRef
  (n.NativePathRef "workspace" relative kind (n.UnspecifiedContent)))

(test
  native-link-builder-transfers-live-events
  (let
    [input (support.sample false)]
    [limits (core.default-limits)]
    (for [capacity (iterator.range 0 3)]
      (let
        [events (builder.event-builder capacity)]
        [count : i64
          (if (> capacity 0)
            1
            0)]
        (when
          (> count 0)
          (builder.append!
            (&mut events)
            (n.ArtifactOrigin "test.app" (string.copy "export") (cast 7 : u64))
            (n.ForcedUndefined (string.copy "symbol"))))
        (match (builder.finish
          events
          (& input.profile)
          (n.Relocatable)
          "test.app"
          (__tl_make-array n.LogicalRoot 0)
          (n.HermeticInputs)
          (& limits))
          [(builder.BuildRejected why) (test.assert-true false why)]
          [(builder.BuiltManifest output)
            (test.assert-i64-eq
              (array-length output.events)
              count
              "empty, full and partial builders retain exactly their live slots")
            (when
              (> count 0)
              (let
                [event (& (array-ref output.events 0))]
                (test.assert-true
                  (and
                    (= event.ordinal (cast 0 : u64))
                    (string.eq (& event.id) "e0")
                    (match event.provenance
                      [(n.ArtifactOrigin artifact export index)
                        (and
                          (string.eq (& artifact) "test.app")
                          (string.eq (& export) "export")
                          (= index (cast 7 : u64)))]
                      [_ false])
                    (match event.payload
                      [(n.ForcedUndefined name) (string.eq (& name) "symbol")]
                      [_ false]))
                  "transferred events retain identity, provenance and owned payloads")))])))))

(test
  native-link-builder-canonical-hardening-controls
  (for [target (iterator.range 0 2)]
    (let
      [input (support.sample (= target 1))]
      [profile (clone.deep input.profile)]
      [limits (core.default-limits)]
      [events (builder.event-builder 16)]
      (for [i (iterator.range 0 9)]
        (set!
          (array-ref profile.hardening i)
          (clone.deep (array-ref input.profile.hardening (- 8 i)))))
      (builder.append-profile-controls!
        (&mut events)
        (& profile)
        (& input.manifest.output)
        (& limits))
      (test.assert-true
        (and events.ok (= events.count 16))
        "permuted rows fill the builder")
      (for [i (iterator.range 0 9)]
        (let
          [event (& (array-ref events.slots (+ 7 i)))]
          (test.assert-true
            (match event.payload
              [(n.Control (n.HardeningControl row))
                (= (core.hardening-index (& row.feature)) i)]
              [_ false])
            "hardening controls use v1 feature order")
          (test.assert-true
            (match event.provenance
              [(n.ProfileRowOrigin _ field index)
                (and (string.eq (& field) "hardening") (= index (cast i : u64)))]
              [_ false])
            "provenance index identifies the feature")))
      (match (builder.finish
        events
        (& profile)
        (clone.deep input.manifest.output)
        (clone.deep input.manifest.artifact-id)
        (clone.deep input.manifest.roots)
        (n.HermeticInputs)
        (& limits))
        [(builder.BuiltManifest actual)
          (match (records.encode-manifest-record (& actual) (& limits.wire))
            [(codec.NativeBytes bytes)
              (match (records.encode-manifest-record
                (& input.manifest)
                (& limits.wire))
                [(codec.NativeBytes expected)
                  (test.assert-true
                    (codec.bytes-equal? (& bytes) (& expected))
                    "equivalent profiles build byte-identical manifests")]
                [_ (test.assert-true false "reference manifest must encode")])]
            [_ (test.assert-true false "permuted manifest must encode")])]
        [_ (test.assert-true false "permuted manifest must build")]))))

(test
  native-link-builder-control-shape-before-emission
  (let
    [input (support.sample false)]
    [limits (core.default-limits)]
    [full (builder.event-builder 1)]
    [invalid (builder.event-builder 16)]
    (builder.append!
      (&mut full)
      (n.CommandLineOrigin (cast 0 : u64))
      (n.BeginGroup (cast 12 : u64)))
    (builder.append-profile-controls!
      (&mut full)
      (& input.profile)
      (& input.manifest.output)
      (& limits))
    (test.assert-true
      (and (not full.ok) (= full.count 1))
      "a full builder emits no controls")
    (test.assert-true
      (match (& (array-ref full.slots 0).payload)
        [(n.BeginGroup id) (= id (cast 12 : u64))]
        [_ false])
      "rejection leaves the existing event intact")
    (set! invalid.count -1)
    (builder.append-profile-controls!
      (&mut invalid)
      (& input.profile)
      (& input.manifest.output)
      (& limits))
    (test.assert-true
      (and (not invalid.ok) (= invalid.count -1))
      "invalid builder state is rejected")
    (for [row-count (iterator.range 8 11)]
      (let
        [profile (clone.deep input.profile)]
        [events (builder.event-builder 16)]
        (if (= row-count 9)
          (set!
            (array-ref profile.hardening 8)
            (clone.deep (array-ref profile.hardening 0)))
          (set! profile.hardening (__tl_make-array n.HardeningRow row-count)))
        (builder.append-profile-controls!
          (&mut events)
          (& profile)
          (& input.manifest.output)
          (& limits))
        (test.assert-true
          (and (not events.ok) (= events.count 0))
          "missing, extra, or duplicate hardening rows emit no controls")))))

(test
  native-link-builder-control-capacity-and-budget-boundaries
  (let
    [input (support.sample false)]
    [limits (core.default-limits)]
    [exact (builder.event-builder 16)]
    [oversize (builder.event-builder 16)]
    [explicit (builder.event-builder 16)]
    [short (builder.event-builder 16)]
    [invalid (builder.event-builder 16)]
    [check (budget.new (& limits.wire))]
    (budget.observe n.NativeToolchainProfile input.profile (&mut check))
    (set! limits.max-events 16)
    (set!
      limits.wire.max-string-bytes
      (+ check.strings (* 16 (string.string-length (& input.profile.id)))))
    (builder.append-profile-controls!
      (&mut exact)
      (& input.profile)
      (& input.manifest.output)
      (& limits))
    (test.assert-true
      (and exact.ok (= exact.count 16))
      "exact capacity and borrowed-data budget are admitted")
    (builder.append-controls-with-section-gc!
      (&mut explicit)
      (& input.profile)
      (& input.manifest.output)
      (n.CollectUnusedSections)
      (builder.ExplicitSectionGcOrigin
        (n.CompilerRuntimeOrigin
          "an-explicit-control-origin-with-more-bytes-than-the-profile-identity"
          (cast 0 : u64)))
      (& limits))
    (test.assert-true
      (and (not explicit.ok) (= explicit.count 0))
      "an over-budget explicit origin emits no controls")
    (set! limits.wire.max-string-bytes (- limits.wire.max-string-bytes 1))
    (builder.append-profile-controls!
      (&mut oversize)
      (& input.profile)
      (& input.manifest.output)
      (& limits))
    (test.assert-true
      (and (not oversize.ok) (= oversize.count 0))
      "over-budget data emits no controls")
    (set! limits.max-events 15)
    (builder.append-profile-controls!
      (&mut short)
      (& input.profile)
      (& input.manifest.output)
      (& limits))
    (test.assert-true
      (and
        (not short.ok)
        (= short.count 0)
        (string.eq
          (& short.error)
          "profile controls exceed event capacity or limit"))
      "event limit is checked before observing profile data")
    (set! limits.max-events -1)
    (builder.append-profile-controls!
      (&mut invalid)
      (& input.profile)
      (& input.manifest.output)
      (& limits))
    (test.assert-true
      (and
        (not invalid.ok)
        (= invalid.count 0)
        (string.eq (& invalid.error) "invalid control builder limits"))
      "invalid limits emit no controls")))

(test
  native-link-identical-payloads-retain-all-origin-classes
  (let
    [input : n.NativeLinkSemanticInput (support.sample false)]
    [limits : core.NativeLinkLimits (core.default-limits)]
    [events : builder.NativeEventBuilder (builder.event-builder 23)]
    [origins : (__tl_dyn-array n.NativeLinkProvenance)
      (__tl_make-array n.NativeLinkProvenance 7)]
    [roots : (__tl_dyn-array n.LogicalRoot) (__tl_make-array n.LogicalRoot 1)]
    (set!
      (array-ref roots 0)
      (n.LogicalRoot "workspace" (n.UnspecifiedContent)))
    (set! (array-ref origins 0) (n.CommandLineOrigin (cast 0 : u64)))
    (set!
      (array-ref origins 1)
      (n.SourceOrigin
        "src.main"
        "foreign"
        (n.SourceSpan (cast 1 : u64) (cast 2 : u64))))
    (set!
      (array-ref origins 2)
      (n.PackageOrigin
        (path (n.PackageManifestFile) "typelisp.pkg")
        "app"
        "objects"
        (cast 0 : u64)))
    (set!
      (array-ref origins 3)
      (n.DependencyOrigin
        "app"
        "dep"
        (path (n.PackageManifestFile) "dep/typelisp.pkg")
        "objects"
        (cast 0 : u64)))
    (set!
      (array-ref origins 4)
      (n.ArtifactOrigin "artifact" "export" (cast 0 : u64)))
    (set!
      (array-ref origins 5)
      (n.ObjectDirectiveOrigin
        (path (n.ObjectFile) "directive.o")
        (cast 0 : u64)))
    (set!
      (array-ref origins 6)
      (n.CompilerRuntimeOrigin "typelisp.runtime.v1" (cast 0 : u64)))
    (builder.append-profile-controls!
      (&mut events)
      (& input.profile)
      (& input.manifest.output)
      (& limits))
    (for [i (iterator.range 0 7)]
      (builder.append!
        (&mut events)
        (clone.deep (array-ref origins i))
        (n.FileInput (path (n.ObjectFile) "same.o"))))
    (match (builder.finish
      events
      (& input.profile)
      (clone.deep input.manifest.output)
      "app"
      roots
      (n.HermeticInputs)
      (& limits))
      [(builder.BuiltManifest value)
        (set! input.manifest value)
        (let
          [validation : core.NativeLinkValidation
            (core.validate (& input) (& limits))]
          (test.assert-true
            validation.ok
            "all seven provenance classes admitted")
          (test.assert-i64-eq
            (array-length input.manifest.events)
            23
            "duplicates remain seven distinct ordered events")
          (for [i (iterator.range 0 7)]
            (let
              [event : (& i n.NativeLinkEvent)
                (& (array-ref input.manifest.events (+ i 16)))]
              (test.assert-true
                (= event.ordinal (cast (+ i 16) : u64))
                "deterministic original ordinal")
              (test.assert-true
                (match event.payload
                  [(n.FileInput p) (string.eq (& p.relative) "same.o")]
                  [_ false])
                "equal file payload retained"))))]
      [_ (test.assert-true false "builder must finish")])))

(test
  native-link-dependency-requirements-one-linux-group
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    [rows : (__tl_dyn-array dependencies.NativeDependencyRequirement)
      (__tl_make-array dependencies.NativeDependencyRequirement 4)]
    [linux : builder.NativeEventBuilder (builder.event-builder 6)]
    [windows : builder.NativeEventBuilder (builder.event-builder 4)]
    (for [i (iterator.range 0 4)]
      (set!
        (array-ref rows i)
        (dependencies.NativeDependencyRequirement
          "app"
          "dep"
          (path (n.PackageManifestFile) "dep/typelisp.pkg")
          "linux-libraries"
          (cast i : u64)
          (match i
            [0 (dependencies.RequirementLibrary "m")]
            [1 (dependencies.RequirementSearchRoot "sdk")]
            [2
              (dependencies.RequirementExternalArgument
                (n.ExternalCompatibilityArg "-Wl,--literal @x"))]
            [_
              (dependencies.RequirementArchive
                (path (n.StaticArchiveFile) "dep/libdep.a"))]))))
    (dependencies.append-dependency-requirements!
      (&mut linux)
      (n.LinuxX86_64)
      (& rows)
      (cast 9 : u64)
      (n.CompilerRuntimeOrigin "dependency-group" (cast 0 : u64))
      (& limits))
    (dependencies.append-dependency-requirements!
      (&mut windows)
      (n.WindowsX86_64)
      (& rows)
      (cast 9 : u64)
      (n.CompilerRuntimeOrigin "dependency-group" (cast 0 : u64))
      (& limits))
    (test.assert-true
      (and linux.ok windows.ok (= linux.count 6) (= windows.count 4))
      "Linux has exactly one surrounding group")
    (test.assert-true
      (match (& (array-ref linux.slots 0).payload)
        [(n.BeginGroup id) (= id (cast 9 : u64))]
        [_ false])
      "begin group")
    (test.assert-true
      (match (& (array-ref linux.slots 5).payload)
        [(n.EndGroup id) (= id (cast 9 : u64))]
        [_ false])
      "end group")
    (test.assert-true
      (match (& (array-ref linux.slots 4).payload)
        [(n.FileInput p)
          (match p.kind
            [(n.StaticArchiveFile) true]
            [_ false])]
        [_ false])
      "archive has its own typed input class")
    (for [i (iterator.range 0 4)]
      (test.assert-true
        (match (& (array-ref linux.slots (+ i 1)).provenance)
          [(n.DependencyOrigin from to manifest field index)
            (and
              (string.eq (& from) "app")
              (string.eq (& to) "dep")
              (string.eq (& manifest.relative) "dep/typelisp.pkg")
              (string.eq (& field) "linux-libraries")
              (= index (cast i : u64)))]
          [_ false])
        "each input retains the declaring package, manifest, field and index"))))

(test
  native-link-dependency-archive-cannot-change-input-class
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    [rows : (__tl_dyn-array dependencies.NativeDependencyRequirement)
      (__tl_make-array dependencies.NativeDependencyRequirement 1)]
    [events : builder.NativeEventBuilder (builder.event-builder 3)]
    (set!
      (array-ref rows 0)
      (dependencies.NativeDependencyRequirement
        "app"
        "dep"
        (path (n.PackageManifestFile) "typelisp.pkg")
        "archives"
        (cast 0 : u64)
        (dependencies.RequirementArchive
          (path (n.ObjectFile) "not-an-archive.o"))))
    (dependencies.append-dependency-requirements!
      (&mut events)
      (n.LinuxX86_64)
      (& rows)
      (cast 1 : u64)
      (n.CompilerRuntimeOrigin "dependency-group" (cast 0 : u64))
      (& limits))
    (test.assert-false
      events.ok
      "archive requirement cannot silently become an object input")
    (test.assert-true
      (string.eq
        (& events.error)
        "dependency archive requires StaticArchiveFile kind")
      "builder retains the first precise error")))