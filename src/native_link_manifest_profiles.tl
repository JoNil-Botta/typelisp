;# Compiler-owned freestanding data only. No probing, SDK paths, import
;# archives, libc or CRT defaults. A capability names an admitted semantic
;# contract; it does not certify a particular writer or final image.
(import native_link_manifest_types as n)
(import native_link_manifest_windows_imports as windows_imports)
(import compiler_runtime_bindings as runtime)
(import stdlib.iterator)
(import stdlib.string)

(define elf-dwarf-profile-id : String
  "typelisp-freestanding-linux-x86_64-dwarf-v1")

(define (freestanding-elf-dwarf-profile) : n.NativeToolchainProfile
  (let
    [profile (freestanding-profile (n.LinuxX86_64))]
    (set! profile.id (string.copy (& elf-dwarf-profile-id)))
    (set! profile.debug.form (n.DwarfDebug))
    (for [i (iterator.range 0 (array-length profile.capabilities))]
      (let
        [row (&mut (array-ref profile.capabilities i))]
        (match row.kind
          [(or (n.Dwarf) (n.Unwind))
            (set! (deref row).support (n.Supported (n.Implemented)))
            (set! (deref row).helper-id "typelisp.runtime.v1")]
          [_ unit])))
    profile))

(defenum ReservedProfileIdentity
  (ReservedProfile n.ContentIdentity)
  (CustomProfile))

;; SHA-256 of the independent kind-2 wire goldens for the reserved records
;; (profile schema v2).
(define (reserved-profile-identity [id : (& str)]) : ReservedProfileIdentity
  (when
    (string.eq id (& elf-dwarf-profile-id))
    (let
      [sha256 : (Array u8 32)
        (array
          174
          239
          95
          228
          133
          38
          168
          203
          15
          187
          115
          80
          246
          59
          76
          146
          104
          95
          105
          81
          206
          70
          77
          225
          22
          87
          230
          232
          100
          71
          131
          216)]
      (return (ReservedProfile (n.ContentIdentity (cast 1 : u32) sha256)))))
  (if (string.eq id "typelisp-freestanding-linux-x86_64-v1")
    (let
      [sha256 : (Array u8 32)
        (array
          59
          176
          182
          169
          114
          103
          31
          78
          28
          112
          69
          236
          199
          136
          71
          167
          204
          99
          19
          165
          126
          71
          73
          162
          49
          38
          185
          58
          43
          236
          165
          221)]
      (ReservedProfile (n.ContentIdentity (cast 1 : u32) sha256)))
    (if (string.eq id "typelisp-freestanding-windows-x86_64-v1")
      (let
        [sha256 : (Array u8 32)
          (array
            236
            112
            105
            241
            18
            127
            30
            214
            107
            200
            22
            7
            61
            238
            95
            112
            34
            71
            2
            96
            201
            214
            221
            201
            134
            150
            37
            121
            126
            18
            236
            44)]
        (ReservedProfile (n.ContentIdentity (cast 1 : u32) sha256)))
      (CustomProfile))))

(define (freestanding-capability [kind : n.CapabilityKind] [windows : bool]) : n.CapabilityRow
  (let
    [support : n.CapabilitySupport
      (match (& kind)
        [(or (n.ObjectInputs) (n.ArchiveInputs) (n.WholeArchive) (n.Relocations)
             (n.RuntimeHelpers) (n.OutputRelocatable)
             (n.OutputFreestandingStatic) (n.OutputArchive))
          (n.Supported (n.Implemented))]
        [(or (n.Groups) (n.StaticDynamicPreference))
          (if windows
            (n.Unsupported (n.TargetMismatch))
            (n.Supported (n.Implemented)))]
        [(n.SystemImports)
          (if windows
            (n.Supported (n.Implemented))
            (n.Unsupported (n.TargetMismatch)))]
        [_ (n.Unsupported (n.RequiresTargetConsumer))])]
    [helper : String
      (match (& support)
        [(n.Unsupported _) ""]
        [(n.Supported _)
          (match (& kind)
            [(n.SystemImports) "typelisp.windows-system-imports.v1"]
            [_ "typelisp.runtime.v1"])])]
    (n.CapabilityRow kind support "typelisp.native-link.capability.v1" helper)))

;; Profile row order is independent of the validation bit indices.
(define (freestanding-capabilities [windows : bool]) : (__tl_dyn-array
    n.CapabilityRow)
  (let
    [kinds : (Array n.CapabilityKind 35)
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
        (n.OutputDynamic))]
    [rows (__tl_make-array n.CapabilityRow (array-length kinds))]
    (for [i (iterator.range 0 (array-length kinds))]
      (set!
        (array-ref rows i)
        (freestanding-capability (array-ref kinds i) windows)))
    rows))

(define (freestanding-hardening [windows : bool]) : (__tl_dyn-array
    n.HardeningRow)
  (let
    [features : (Array n.HardeningFeature 9)
      (array
        (n.PositionIndependent)
        (n.AddressRandomization)
        (n.NoExecute)
        (n.NonExecutableStack)
        (n.Relro)
        (n.ControlFlowGuard)
        (n.Cet)
        (n.EhContinuation)
        (n.StackProtector))]
    [rows (__tl_make-array n.HardeningRow (array-length features))]
    (for [i (iterator.range 0 (array-length features))]
      (let
        [feature (array-ref features i)]
        [requirement
          (match (& feature)
            [(n.AddressRandomization)
              (if windows
                (n.Forbidden)
                (n.Off))]
            [_ (n.Off)])]
        (set!
          (array-ref rows i)
          (n.HardeningRow
            feature
            requirement
            "typelisp.native-link.hardening.v1"
            ""))))
    rows))

(define (freestanding-profile [target : n.NativeTarget]) : n.NativeToolchainProfile
  (let
    [windows : bool
      (match (& target)
        [(n.WindowsX86_64) true]
        [_ false])]
    [outputs : (__tl_dyn-array n.NativeOutputKind)
      (__tl_make-array n.NativeOutputKind 3)]
    [runtime-identities : (__tl_dyn-array String) (__tl_make-array String 3)]
    (set! (array-ref outputs 0) (n.Relocatable))
    (set! (array-ref outputs 1) (n.StaticArchive))
    (set! (array-ref outputs 2) (n.FreestandingStaticExecutable))
    (set! (array-ref runtime-identities 0) "typelisp.compiler-startup.v1")
    (set! (array-ref runtime-identities 1) "typelisp.runtime.v1")
    (set!
      (array-ref runtime-identities 2)
      (if windows
        "typelisp.windows-system-imports.v1"
        "typelisp.linux-syscalls.v1"))
    (n.NativeToolchainProfile
      n.profile-schema-version
      (cast 0 : u32)
      (if windows
        "typelisp-freestanding-windows-x86_64-v1"
        "typelisp-freestanding-linux-x86_64-v1")
      (cast 1 : u32)
      target
      (if windows
        "x86_64-pc-windows-msvc"
        "x86_64-unknown-linux-gnu")
      (if windows
        (n.WindowsAMD64)
        (n.SysVAMD64))
      (n.CompilerFreestanding)
      (n.RuntimeVersion (cast 0 : u32) (cast 0 : u32) (cast 0 : u32))
      outputs
      (__tl_make-array n.LogicalRoot 0)
      (__tl_make-array n.ProfileFile 0)
      (__tl_make-array n.ProfileInput 0)
      (__tl_make-array n.ProfileTool 0)
      (__tl_make-array n.ProfileSearchRoot 0)
      runtime-identities
      (n.CompilerEntry "_tl_start")
      (n.CompilerStartup "typelisp.compiler-startup.v1")
      (if windows
        (n.WindowsImagePolicy
          (n.ConsoleSubsystem)
          (cast 5368709120 : u64)
          (cast 4096 : u64)
          (cast 512 : u64)
          (cast runtime.windows-stack-reserve : u64)
          (cast 4096 : u64)
          (cast 1048576 : u64)
          (cast 4096 : u64))
        (n.WindowsImagePolicy
          (n.NoWindowsSubsystem)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)))
      (n.NoInterpreter)
      (if windows
        (windows_imports.windows-system-imports)
        (__tl_make-array n.SystemImport 0))
      (n.DebugPolicy
        (n.NoDebug)
        (if windows
          (n.NoBuildId)
          (n.ContentBuildId))
        (n.NoPdb)
        true)
      (freestanding-capabilities windows)
      (freestanding-hardening windows))))