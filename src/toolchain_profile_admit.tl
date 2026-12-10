;# Shared tail of every explicit toolchain importer (#7510, #7512): the
;# canonical capability order, path leaves and admission of one imported
;# profile through the common native-link validator. Pure; nothing here
;# reads files or runs tools.
(import native_link_manifest_types as n)
(import native_link_manifest_core as core)
(import native_link_manifest_codec as codec)
(import native_link_manifest_builder as builder)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)

;: One admitted profile with its canonical frame and identity, or the first
;: validator diagnostic as `field` and `detail`.
(defenum AdmitResult
  (Admitted n.NativeToolchainProfile (__tl_dyn-array u8) n.ContentIdentity)
  (AdmitRejected String String))

;: Every capability kind in canonical order.
(define (capability-kinds) : (Array n.CapabilityKind 35)
  (array
    (n.ObjectInputs)
    (n.ArchiveInputs)
    (n.SharedInputs)
    (n.ImportLibraryInputs)
    (n.LibrarySearch)
    (n.Groups)
    (n.WholeArchive)
    (n.StaticDynamicPreference)
    (n.DefaultLibraries)
    (n.Directives)
    (n.Exports)
    (n.DefinitionFiles)
    (n.VersionMaps)
    (n.Resources)
    (n.Tls)
    (n.Ifunc)
    (n.Constructors)
    (n.Unwind)
    (n.Dwarf)
    (n.CodeView)
    (n.Relocations)
    (n.DelayLoad)
    (n.ExternalArguments)
    (n.RuntimeHelpers)
    (n.SystemImports)
    (n.OutputRelocatable)
    (n.OutputFreestandingStatic)
    (n.OutputStatic)
    (n.OutputStaticPie)
    (n.OutputPie)
    (n.OutputArchive)
    (n.OutputElfDso)
    (n.OutputPeDll)
    (n.OutputImportLibrary)
    (n.OutputDynamic)))

;: The last `/`-separated component of a normalized relative path.
(define (leaf [text : (& s str)]) : String
  (let
    [length : i64 (string.string-length text)]
    [start : i64 0]
    (for [i (iterator.range 0 length)]
      (when (= (cast (string.string-ref text i) : i64) 47) (set! start (+ i 1))))
    (string.substring text start (- length start))))

;: Admit one profile through the common validator against a minimal
;: manifest carrying only the explicit v1 controls (plus a soname when
;: `soname` is nonempty). Validation encodes the profile once; that frame and
;: the manifest's checked digest are the result.
(define (admit
  [profile : n.NativeToolchainProfile]
  [output : n.NativeOutputKind]
  [soname : String]) : AdmitResult
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    [events : builder.NativeEventBuilder (builder.event-builder 32)]
    (builder.append-profile-controls!
      (&mut events)
      (& profile)
      (& output)
      (& limits))
    (when
      (> (string.string-length (& soname)) 0)
      (builder.append!
        (&mut events)
        (n.ProfileRowOrigin
          (string.copy (& profile.id))
          "soname"
          (cast 0 : u64))
        (n.Control (n.SonameControl soname))))
    (match (builder.finish
      events
      (& profile)
      output
      "toolchain-profile-import"
      (__tl_make-array n.LogicalRoot 0)
      (n.HermeticInputs)
      (& limits))
      [(builder.BuildRejected text) (AdmitRejected "profile.controls" text)]
      [(builder.BuiltManifest manifest)
        (let
          [input : n.NativeLinkSemanticInput
            (n.NativeLinkSemanticInput manifest profile)]
          [frame : byte_buf.ByteBuf (byte_buf.new)]
          [validation : core.NativeLinkValidation
            (core.validate-into!
              (& input)
              (& limits)
              (codec.RetainProfileFrame (&mut frame)))]
          (if validation.ok
            (Admitted
              (clone.deep input.profile)
              (byte_buf.to-array frame)
              (clone.deep input.manifest.profile.content))
            (AdmitRejected
              (if (> validation.count 0)
                (clone.deep (array-ref validation.diagnostics 0).field)
                "profile")
              (if (> validation.count 0)
                (clone.deep (array-ref validation.diagnostics 0).detail)
                "profile validation incomplete"))))])))