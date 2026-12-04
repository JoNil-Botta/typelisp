;; Publication target is a new private build/run path supplied by the driver.
(import linker_elf_static_image as image)
(import linker_elf_static_input as input)
(import linker_ar_dialect_reader as ar)
(import linker_static_graph as graph)
(import native_link_manifest_types as native)
(import native_link_manifest_profiles as profiles)
(import native_link_manifest_builder as builder)
(import native_link_manifest_core as manifest)
(import stdlib.iterator)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.clone)
(import stdlib.byte_buf)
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

;; The invocation binds the generated object and optional hydrated stdlib
;; archive to logical file identities. Staging and publication paths are
;; supplied separately by the driver.
(define (closed-plan
  [profile : (& native.NativeToolchainProfile)]
  [has-archive? : bool]
  [origins : LinkInputOrigins]
  [limits : (& manifest.NativeLinkLimits)]) : ResultPlan
  (let
    [output (native.FreestandingStaticExecutable)]
    [events (builder.event-builder 18)]
    [roots (__tl_make-array native.LogicalRoot 1)]
    (set!
      (array-ref roots 0)
      (native.LogicalRoot "compiler" (native.UnspecifiedContent)))
    (builder.append!
      (&mut events)
      origins.object
      (native.FileInput
        (native.NativePathRef
          "compiler"
          "program.o"
          (native.ObjectFile)
          (native.UnspecifiedContent))))
    (when
      has-archive?
      (builder.append!
        (&mut events)
        origins.archive
        (native.FileInput
          (native.NativePathRef
            "compiler"
            "archive.a"
            (native.StaticArchiveFile)
            (native.UnspecifiedContent)))))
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

(define (link-graph
  [g : (&mut graph.Graph)]
  [plan : (& native.NativeLinkManifest)]
  [object : (& str)]
  [archive : (& str)]
  [path : (& str)]
  [strip-debug : bool]) : graph.Status
  (let
    [groups : names.Map (names.with-capacity 32)]
    [entry : String ""]
    (when
      (> (fs.file-size-status object) input.max-input)
      (return
        (Err (graph.capacity! g "static ELF input exceeds reader capacity"))))
    (for [i (iterator.range 0 (array-length (& plan.events)))]
      (match (array-ref plan.events i).payload
        [(native.FileInput file)
          (match file.kind
            [(native.ObjectFile)
              (match (io.try-read-file object)
                [(ErrIoBytes e) (return (Err (io.error-message e)))]
                [(OkIoBytes contents)
                  (try
                    (input.add-object!
                      g
                      (&mut groups)
                      (& (byte_buf.to-array contents))
                      strip-debug))])]
            [(native.StaticArchiveFile)
              (when
                (> (fs.file-size-status archive) input.max-input)
                (return
                  (Err
                    (graph.capacity!
                      g
                      (ar.diagnostic
                        archive
                        -1
                        -1
                        0
                        "archive exceeds input limit")))))
              (match (io.try-read-file archive)
                [(ErrIoBytes e) (return (Err (io.error-message e)))]
                [(OkIoBytes contents)
                  (try
                    (input.extract!
                      g
                      (&mut groups)
                      archive
                      (& (byte_buf.to-string contents))
                      strip-debug))])]
            [_ (return (Err "unsupported closed ELF input kind"))])]
        [(native.Control (native.EntryControl (native.CompilerEntry name)))
          (set! entry (string.copy (& name)))]
        [_ unit]))
    (let
      [out : byte_buf.ByteBuf
        (byte_buf.from-array (try (image.render! g (& entry))))]
      (publish path (byte_buf.as-bytes (& out))))))

(defenum LinkResult
  (Linked)
  (Capacity String)
  (Failed String))

(clone.gen-clone LinkResult)

(define (link
  [object : (& str)]
  [archive : (& str)]
  [path : (& str)]
  [origins : LinkInputOrigins]
  [strip-debug : bool]) : LinkResult
  (let
    [profile (profiles.freestanding-profile (native.LinuxX86_64))]
    [limits (manifest.default-limits)]
    [plan
      (match (closed-plan
        (& profile)
        (not (string.eq archive ""))
        origins
        (& limits))
        [(Ok value) value]
        [(Err why) (return (Failed why))])]
    [semantic (native.NativeLinkSemanticInput plan profile)]
    [decision
      (manifest.classify (& semantic) (manifest.InternalBackend) (& limits))]
    (unless
      decision.validation.ok
      (let
        [diagnostic (& (array-ref decision.validation.diagnostics 0))]
        (return
          (Failed
            (cat.str-cat
              (string.copy (& diagnostic.field))
              ": "
              (string.copy (& diagnostic.detail)))))))
    (let
      [g : graph.Graph (graph.new)]
      (match (link-graph
        (&mut g)
        (& semantic.manifest)
        object
        archive
        path
        strip-debug)
        [(Ok) (Linked)]
        [(Err reason)
          (if g.capacity-exceeded
            (Capacity reason)
            (Failed reason))]))))