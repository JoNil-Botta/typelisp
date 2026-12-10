;; Publication target is a new private build/run path supplied by the driver.
(import linker_elf_static_image as image)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_input as input)
(import linker_ar_dialect_reader as ar)
(import linker_static_graph as graph)
(import linker_explain as explain)
(import linker_explain_render as explain_render)
(import native_link_manifest_types as native)
(import native_link_manifest_profiles as profiles)
(import native_link_manifest_builder as builder)
(import native_link_manifest_core as manifest)
(import native_link_manifest_records as records)
(import stdlib.arena)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.clone)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(define (publish [path : (& str)] [bytes : (& bytes)]) : graph.Status
  (let
    [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
    [fd : i64
      (unsafe
        (io.platform-open
          (io.array-const-ptr path-bytes)
          (io.open-write-create-new-flags)
          511))]
    (when
      (< fd 0)
      (return
        (Err
          (io.error-message (io.error-from-status path (io.last-error-code))))))
    (let
      [status : i64
        (unsafe
          (io.write-bytes-fd-status fd bytes))]
      [closed : i64
        (unsafe
          (io.platform-close fd))]
      (when (and (= status 0) (< closed 0)) (set! status (io.last-error-code)))
      (if (= status 0)
        (Ok)
        (Err (io.error-message (io.error-from-status path status)))))))

(defenum ResultPlan
  (Ok native.NativeLinkManifest)
  (Err String))

(defstruct LinkInputOrigins
  (object native.NativeLinkProvenance)
  (archive native.NativeLinkProvenance))

(define (compiler-link-origins) : LinkInputOrigins
  (LinkInputOrigins
    (native.ArtifactOrigin
      "typelisp.closed-executable"
      "native-object"
      (cast 0 : u64))
    (native.CompilerRuntimeOrigin "typelisp.hydrated-stdlib" (cast 0 : u64))))

(define (append-closed-input!
  [events : (&mut builder.NativeEventBuilder)]
  [origin : native.NativeLinkProvenance]
  [path : String]
  [kind : native.NativeFileKind]) : unit
  (builder.append!
    events
    origin
    (native.FileInput
      (native.NativePathRef "compiler" path kind (native.UnspecifiedContent)))))

;; The invocation binds the generated object and optional hydrated stdlib
;; archive to logical file identities. Staging and publication paths are
;; supplied separately by the driver.
(define (closed-plan
  [profile : (& native.NativeToolchainProfile)]
  [has-archive? : bool]
  [origins : LinkInputOrigins]
  [limits : (& manifest.NativeLinkLimits)]) : ResultPlan
  (let
    [events (builder.event-builder 18)]
    (append-closed-input!
      (&mut events)
      origins.object
      "program.o"
      (native.ObjectFile))
    (when
      has-archive?
      (append-closed-input!
        (&mut events)
        origins.archive
        "archive.a"
        (native.StaticArchiveFile)))
    (finish-closed-plan events profile limits)))

(define (finish-closed-plan
  [events : builder.NativeEventBuilder]
  [profile : (& native.NativeToolchainProfile)]
  [limits : (& manifest.NativeLinkLimits)]) : ResultPlan
  (let
    [output (native.FreestandingStaticExecutable)]
    [roots (__tl_make-array native.LogicalRoot 1)]
    (set!
      (array-ref roots 0)
      (native.LogicalRoot "compiler" (native.UnspecifiedContent)))
    (builder.append-controls-with-section-gc!
      (&mut events)
      profile
      (& output)
      (native.CollectUnusedSections)
      (builder.ExplicitSectionGcOrigin
        (native.CompilerRuntimeOrigin
          "typelisp.closed-elf.section-gc"
          (cast 0 : u64)))
      limits)
    (match (builder.finish-with-profile-binding
      events
      profile
      output
      "typelisp.closed-executable"
      roots
      (native.HermeticInputs)
      limits
      (profiles.reserved-profile-identity (& profile.id)))
      [(BuiltManifest value) (Ok value)]
      [(BuildRejected why) (Err why)])))

(define (read-closed-inputs!
  [g : (&mut graph.Graph)]
  [object : (& str)]
  [archive : (& str)]
  [strip-debug : bool]
  [require-dwarf? : bool]) : graph.Status
  (let
    [groups : names.Map (names.with-capacity 32)]
    (when
      (> (fs.file-size-status object) input.max-input)
      (return
        (Err (graph.capacity! g "static ELF input exceeds reader capacity"))))
    ;; Input bytes live in a scratch arena; the graph keeps copies only.
    (with
      ([scratch (arena.make) arena.destroy-safe!])
      (match (in-arena scratch (io.try-read-file object))
        [(ErrIoBytes _) (return (Err (input.read-failure object)))]
        [(OkIoBytes contents)
          (let
            [_ (in-arena scratch (input.whole-file! (&mut contents)))]
            (try
              (input.add-object! g (&mut groups) (& contents.slots) strip-debug)))]))
    (when
      (and require-dwarf? (not (input.has-dwarf-cu? g)))
      (return (Err "DwarfDebug requires a compiler DWARF compilation unit")))
    (when (string.eq archive "") (return (Ok)))
    (when
      (> (fs.file-size-status archive) input.max-input)
      (return
        (Err
          (graph.archive-capacity!
            g
            archive
            -1
            "archive exceeds input limit"
            (ar.diagnostic archive -1 -1 0 "archive exceeds input limit")))))
    (with
      ([scratch (arena.make) arena.destroy-safe!])
      (match (in-arena scratch (io.try-read-file archive))
        [(ErrIoBytes _) (Err (input.read-failure archive))]
        [(OkIoBytes contents)
          (let
            ;; `text` aliases `contents`; both die with `scratch`.
            [text
              (in-arena
                scratch
                (unsafe
                  (input.file-text (& contents))))]
            (input.extract! g (&mut groups) archive (& text) strip-debug))]))))

(define (closed-profile [dwarf? : bool]) : native.NativeToolchainProfile
  (if dwarf?
    (profiles.freestanding-elf-dwarf-profile)
    (profiles.freestanding-profile (native.LinuxX86_64))))

(defstruct BuildIdInput
  (policy build_id.Policy)
  (manifest byte_buf.ByteBuf)
  (profile byte_buf.ByteBuf))

(defenum ManifestFrameResult
  (Ok byte_buf.ByteBuf)
  (Err String))

(define (encode-build-id-manifest
  [plan : (& native.NativeLinkManifest)]
  [limits : (& manifest.NativeLinkLimits)]) : ManifestFrameResult
  (match (records.encode-manifest-record plan (& limits.wire))
    [(NativeBytes data) (Ok (byte_buf.from-array data))]
    [(NativeEncodeFailed _) (Err "cannot encode ELF build ID manifest")]))

(define (build-id-input
  [semantic : (& s native.NativeLinkSemanticInput)]
  [manifest-frame : byte_buf.ByteBuf]
  [profile-frame : byte_buf.ByteBuf]) : BuildIdInput
  (let
    [plan : (& s native.NativeLinkManifest) (& semantic.manifest)]
    (BuildIdInput
      (build_id.select-policy
        (clone.deep plan.target)
        (build_id.FinalLink (clone.deep plan.output))
        (& semantic.profile.debug.build-id))
      manifest-frame
      profile-frame)))

(defstruct ClosedInput
  (entry String)
  (id BuildIdInput))

(defenum ClosedInputResult
  (Ok ClosedInput)
  (Err String))

(define (admit-closed-input
  [has-archive? : bool]
  [dwarf? : bool]
  [origins : LinkInputOrigins]
  [limits : (& manifest.NativeLinkLimits)]) : ClosedInputResult
  (let
    [profile (closed-profile dwarf?)]
    [plan (try (closed-plan (& profile) has-archive? origins limits))]
    (admit-plan plan profile limits)))

;; The closed profile is compiled-in data, so its validated content digest
;; stands in for the profile record in the build ID transcript.
(define (admit-plan
  [plan : native.NativeLinkManifest]
  [profile : native.NativeToolchainProfile]
  [limits : (& manifest.NativeLinkLimits)]) : ClosedInputResult
  (let
    [semantic (native.NativeLinkSemanticInput plan profile)]
    [decision
      (manifest.classify-reserved-profile
        (& semantic)
        (manifest.InternalBackend)
        limits)]
    (unless
      decision.validation.ok
      (let
        [diagnostic (& (array-ref decision.validation.diagnostics 0))]
        (return
          (Err
            (cat.str-cat
              (string.copy (& diagnostic.field))
              ": "
              (string.copy (& diagnostic.detail)))))))
    (let
      [digest : (__tl_dyn-array u8) (__tl_make-array u8 32)]
      [entry
        (match (& semantic.profile.entry)
          [(native.CompilerEntry name) (string.copy name)]
          [_ (return (Err "static ELF requires a compiler entry"))])]
      (for [i (iterator.range 0 32)]
        (set!
          (array-ref digest i)
          (array-ref semantic.manifest.profile.content.sha256 i)))
      (Ok
        (ClosedInput
          entry
          (build-id-input
            (& semantic)
            (try (encode-build-id-manifest (& semantic.manifest) limits))
            (byte_buf.from-array digest)))))))

(defenum LinkResult
  (Linked)
  (Failed graph.Failure))

(clone.gen-clone LinkResult)

(defenum DebugSections
  (Strip)
  (Preserve)
  (RequireDwarf))

;; A link's result and, when it was asked for, its explanation: the decision
;; ledger recorded during this link, rendered on success or failure.
(defstruct Explained
  (result LinkResult)
  (explanation String))

(define (link-with-debug-sections
  [object : (& str)]
  [archive : (& str)]
  [path : (& str)]
  [origins : LinkInputOrigins]
  [debug : DebugSections]
  [explain? : bool]) : Explained
  (let
    [g : graph.Graph (graph.new)]
    (explain.set-enabled! (&mut g.explain) explain?)
    (let
      [result (link-graph! (&mut g) object archive path origins debug)]
      (Explained
        result
        (if explain?
          (explain_render.render (& g) explain_render.default-max-rows)
          "")))))

(define (link-graph!
  [g : (&mut graph.Graph)]
  [object : (& str)]
  [archive : (& str)]
  [path : (& str)]
  [origins : LinkInputOrigins]
  [debug : DebugSections]) : LinkResult
  (let
    [limits (manifest.default-limits)]
    [require-dwarf?
      (match (& debug)
        [(RequireDwarf) true]
        [_ false])]
    [strip?
      (match (& debug)
        [(Strip) true]
        [_ false])]
    (match (read-closed-inputs! g object archive strip? require-dwarf?)
      [(Err reason) (return (Failed (graph.failed g reason)))]
      [(Ok) unit])
    (let
      [closed
        (match (admit-closed-input
          (not (string.eq archive ""))
          (or require-dwarf? (and (not strip?) (input.has-dwarf-cu? g)))
          origins
          (& limits))
          [(Ok value) value]
          [(Err why) (return (Failed (graph.failed g why)))])]
      (match (image.render!
        g
        (& closed.entry)
        closed.id.policy
        (byte_buf.as-bytes (& closed.id.manifest))
        (byte_buf.as-bytes (& closed.id.profile)))
        [(Ok data)
          (let
            [out (byte_buf.from-array data)]
            (match (publish path (byte_buf.as-bytes (& out)))
              [(Ok) (Linked)]
              [(Err why) (Failed (graph.Failure (graph.OutputWrite) why))]))]
        [(Err why) (Failed (graph.failed g why))]))))

(define (link
  [object : (& str)]
  [archive : (& str)]
  [path : (& str)]
  [origins : LinkInputOrigins]
  [strip-debug : bool]) : LinkResult
  (let
    [linked
      (link-with-debug-sections
        object
        archive
        path
        origins
        (if strip-debug
          (Strip)
          (Preserve))
        false)]
    linked.result))