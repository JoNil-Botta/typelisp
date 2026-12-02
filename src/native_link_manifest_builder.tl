;# Builders preserve one provenance record per event, including duplicates.
;# Dependency requirements retain declaration order inside a single Linux
;# group. They do not import, parse or migrate legacy producer inputs.
(import native_link_manifest_types as n)
(import native_link_manifest_codec as codec)
(import native_link_manifest_core as core)
(import native_link_manifest_budget as budget)
(import native_link_manifest_profiles as profiles)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)

(defstruct NativeEventBuilder
  (slots (__tl_dyn-array n.NativeLinkEvent))
  (count i64)
  (ok bool)
  (error String))

(defenum NativeBuildResult
  (BuiltManifest n.NativeLinkManifest)
  (BuildRejected String))

(defenum SectionGcOrigin
  (ProfileSectionGcOrigin)
  (ExplicitSectionGcOrigin n.NativeLinkProvenance))

(define (event-builder [capacity : i64]) : NativeEventBuilder
  (let
    [valid : bool (and (>= capacity 0) (<= capacity 65536))]
    (NativeEventBuilder
      (__tl_make-array
        n.NativeLinkEvent
        (if valid
          capacity
          0))
      0
      valid
      (if valid
        ""
        "builder capacity must be between zero and 65536"))))

(define (append!
  [builder : (&mut b NativeEventBuilder)]
  [origin : n.NativeLinkProvenance]
  [payload : n.NativeEventPayload]) : unit
  (when (not builder.ok) (return unit))
  (when
    (or (< builder.count 0) (>= builder.count (array-length builder.slots)))
    (set! builder.ok false)
    (set! builder.error "event builder capacity exceeded")
    (return unit))
  (let
    [ordinal : i64 builder.count]
    (set!
      (array-ref builder.slots ordinal)
      (n.NativeLinkEvent
        (cast ordinal : u64)
        (str_cat.str-cat "e" (string.int->string ordinal))
        origin
        payload))
    (set! builder.count (+ ordinal 1))
    unit))

;: Add every explicit control required by v1; callers choose the output before
;: generating controls. This introduces no hidden defaults in later consumers.
(define (append-profile-controls!
  [builder : (&mut b NativeEventBuilder)]
  [profile : (& p n.NativeToolchainProfile)]
  [output : (& o n.NativeOutputKind)]
  [limits : (& l core.NativeLinkLimits)]) : unit
  (append-controls-with-section-gc!
    builder
    profile
    output
    (n.KeepAllSections)
    (ProfileSectionGcOrigin)
    limits))

(define (append-controls-with-section-gc!
  [builder : (&mut b NativeEventBuilder)]
  [profile : (& p n.NativeToolchainProfile)]
  [output : (& o n.NativeOutputKind)]
  [section-gc : n.SectionGcPolicy]
  [section-gc-origin : SectionGcOrigin]
  [limits : (& l core.NativeLinkLimits)]) : unit
  (when (not builder.ok) (return unit))
  (when
    (not (core.valid-limits? limits))
    (set! builder.ok false)
    (set! builder.error "invalid control builder limits")
    (return unit))
  (when
    (or (< builder.count 0) (> builder.count (array-length builder.slots)))
    (set! builder.ok false)
    (set! builder.error "event builder count is outside its backing array")
    (return unit))
  (when
    (or
      (< (- (array-length builder.slots) builder.count) 16)
      (< (- limits.max-events builder.count) 16))
    (set! builder.ok false)
    (set! builder.error "profile controls exceed event capacity or limit")
    (return unit))
  (when
    (!= (array-length (& profile.hardening)) 9)
    (set! builder.ok false)
    (set! builder.error "profile controls require exactly nine hardening rows")
    (return unit))
  (let
    [order : (Array i64 9) (make-array i64 9)]
    [seen : i64 0]
    [check : budget.Budget (budget.new (& limits.wire))]
    [profile-origins : i64
      (match (& section-gc-origin)
        [(ProfileSectionGcOrigin) 16]
        [(ExplicitSectionGcOrigin origin)
          (budget.observe n.NativeLinkProvenance (deref origin) (&mut check))
          15])]
    [executable : bool
      (match output
        [(or (n.FreestandingStaticExecutable) (n.StaticExecutable)
             (n.StaticPieExecutable) (n.PieExecutable))
          true]
        [_ false])]
    (budget.observe n.NativeToolchainProfile (deref profile) (&mut check))
    ;; Each profile-origin event retains its own copy of the profile ID.
    (for [_ (iterator.range 0 profile-origins)]
      (budget.charge! (&mut check) 0 (string.string-length (& profile.id))))
    (when
      (not check.ok)
      (set! builder.ok false)
      (set! builder.error "profile controls exceed typed work/retained budget")
      (return unit))
    (for [i (iterator.range 0 9)]
      (let
        [feature : i64
          (core.hardening-index (& (array-ref profile.hardening i).feature))]
        [bit : i64 (shl 1 feature)]
        (when
          (!= (bit-and seen bit) 0)
          (set! builder.ok false)
          (set!
            builder.error
            "profile controls contain a duplicate hardening feature")
          (return unit))
        (set! seen (bit-or seen bit))
        (set! (array-ref order feature) i)))
    (append!
      builder
      (n.ProfileRowOrigin (clone.deep profile.id) "entry" (cast 0 : u64))
      (n.Control
        (n.EntryControl
          (if executable
            (clone.deep profile.entry)
            (n.NoEntry)))))
    (append!
      builder
      (n.ProfileRowOrigin (clone.deep profile.id) "startup" (cast 0 : u64))
      (n.Control
        (n.StartupControl
          (if executable
            (clone.deep profile.startup)
            (n.NoStartup)))))
    (append!
      builder
      (n.ProfileRowOrigin (clone.deep profile.id) "unresolved" (cast 0 : u64))
      (n.Control (n.UnresolvedControl (n.RejectUnresolved))))
    (append!
      builder
      (match section-gc-origin
        [(ProfileSectionGcOrigin)
          (n.ProfileRowOrigin
            (clone.deep profile.id)
            "section-gc"
            (cast 0 : u64))]
        [(ExplicitSectionGcOrigin origin) origin])
      (n.Control (n.SectionGcControl section-gc)))
    (append!
      builder
      (n.ProfileRowOrigin (clone.deep profile.id) "exports" (cast 0 : u64))
      (n.Control (n.ExportsControl (n.ExplicitExports))))
    (append!
      builder
      (n.ProfileRowOrigin (clone.deep profile.id) "debug" (cast 0 : u64))
      (n.Control (n.DebugControl (clone.deep profile.debug))))
    (if (match profile.target
      [(n.WindowsX86_64) true]
      [_ false])
      (append!
        builder
        (n.ProfileRowOrigin
          (clone.deep profile.id)
          "windows-image"
          (cast 0 : u64))
        (n.Control (n.WindowsImageControl (clone.deep profile.windows))))
      (append!
        builder
        (n.ProfileRowOrigin
          (clone.deep profile.id)
          "interpreter"
          (cast 0 : u64))
        (n.Control
          (n.InterpreterControl
            (if executable
              (clone.deep profile.interpreter)
              (n.NoInterpreter))))))
    (for [i (iterator.range 0 9)]
      (append!
        builder
        (n.ProfileRowOrigin (clone.deep profile.id) "hardening" (cast i : u64))
        (n.Control
          (n.HardeningControl
            (clone.deep (array-ref profile.hardening (array-ref order i))))))
      unit)))

(define (take-events [builder : NativeEventBuilder]) : (__tl_dyn-array
    n.NativeLinkEvent)
  (let
    [count : i64 builder.count]
    [slots : (__tl_dyn-array n.NativeLinkEvent) builder.slots]
    (when (= count (array-length slots)) (return slots))
    (let
      [events : (__tl_dyn-array n.NativeLinkEvent)
        (__tl_make-array n.NativeLinkEvent count)]
      (for [i (iterator.range 0 count)]
        (set!
          (array-ref events i)
          (replace!
            (array-ref slots i)
            (n.NativeLinkEvent
              (cast 0 : u64)
              ""
              (n.CommandLineOrigin (cast 0 : u64))
              (n.ForcedUndefined "")))))
      events)))

(defenum ProfileBinding
  (HashProfile)
  (BindReservedProfile))

;; A closed plan can bind a reserved identity before validation. Admission
;; hashes the supplied record and checks that identity before any link I/O.
(define (profile-binding
  [profile : (& p n.NativeToolchainProfile)]
  [binding : ProfileBinding]
  [limits : (& l core.NativeLinkLimits)]) : codec.NativeDigestResult
  (match binding
    [(BindReservedProfile)
      (match (profiles.reserved-profile-identity (& profile.id))
        [(profiles.ReservedProfile identity)
          (return (codec.NativeDigest identity))]
        [_ unit])]
    [_ unit])
  (codec.profile-identity profile (& limits.wire)))

;: Finish binds the exact canonical profile digest. Semantic admission remains
;: explicit through core.validate, so unsupported requests retain diagnostics.
(define (finish
  [builder : NativeEventBuilder]
  [profile : (& p n.NativeToolchainProfile)]
  [output : n.NativeOutputKind]
  [artifact : String]
  [roots : (__tl_dyn-array n.LogicalRoot)]
  [reproducibility : n.ReproducibilityPolicy]
  [limits : (& l core.NativeLinkLimits)]) : NativeBuildResult
  (finish-with-profile-binding
    builder
    profile
    output
    artifact
    roots
    reproducibility
    limits
    (HashProfile)))

(define (finish-with-profile-binding
  [builder : NativeEventBuilder]
  [profile : (& p n.NativeToolchainProfile)]
  [output : n.NativeOutputKind]
  [artifact : String]
  [roots : (__tl_dyn-array n.LogicalRoot)]
  [reproducibility : n.ReproducibilityPolicy]
  [limits : (& l core.NativeLinkLimits)]
  [binding : ProfileBinding]) : NativeBuildResult
  (when
    (not (core.valid-limits? limits))
    (return (BuildRejected "invalid builder limits")))
  (when (not builder.ok) (return (BuildRejected (clone.deep builder.error))))
  (when
    (or (< builder.count 0) (> builder.count (array-length builder.slots)))
    (return (BuildRejected "event builder count is outside its backing array")))
  (when
    (> builder.count limits.max-events)
    (return (BuildRejected "event count limit exceeded")))
  (let
    [check : budget.Budget (budget.new (& limits.wire))]
    [i : i64 0]
    (budget.observe n.NativeToolchainProfile (deref profile) (&mut check))
    (budget.observe (__tl_dyn-array n.LogicalRoot) roots (&mut check))
    (while (and check.ok (< i builder.count))
      (budget.observe
        n.NativeLinkEvent
        (array-ref builder.slots i)
        (&mut check))
      (set! i (+ i 1)))
    (when
      (not check.ok)
      (return
        (BuildRejected
          "live builder data exceeds the typed work/retained budget"))))
  (match (profile-binding profile binding limits)
    [(codec.NativeDigest identity)
      (BuiltManifest
        (n.NativeLinkManifest
          (cast 1 : u32)
          (cast 0 : u32)
          (clone.deep profile.target)
          (clone.deep profile.target-triple)
          (clone.deep profile.abi)
          output
          artifact
          (n.ProfileIdentity (clone.deep profile.id) profile.version identity)
          reproducibility
          roots
          (take-events builder)))]
    [_ (BuildRejected "profile canonical encoding exceeds explicit limits")]))

;: Artifact/export requirements use the same event stream and keep their
;: semantic identity even when a source or CLI event has identical payload.
(define (append-artifact!
  [builder : (&mut b NativeEventBuilder)]
  [artifact : String]
  [export : String]
  [index : u64]
  [payload : n.NativeEventPayload]) : unit
  (append! builder (n.ArtifactOrigin artifact export index) payload))