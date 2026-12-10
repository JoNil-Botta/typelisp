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

(define (freestanding-profile [target : n.NativeTarget]) : n.NativeToolchainProfile
  (let
    [windows : bool
      (match (& target)
        [(n.WindowsX86_64) true]
        [_ false])]
    [outputs : (__tl_dyn-array n.NativeOutputKind)
      (__tl_make-array n.NativeOutputKind 3)]
    [runtime-identities : (__tl_dyn-array String) (__tl_make-array String 3)]
    [capabilities : (__tl_dyn-array n.CapabilityRow)
      (__tl_make-array n.CapabilityRow 35)]
    [hardening : (__tl_dyn-array n.HardeningRow)
      (__tl_make-array n.HardeningRow 9)]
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
    (set!
      (array-ref capabilities 0)
      (n.CapabilityRow
        (n.ObjectInputs)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 1)
      (n.CapabilityRow
        (n.ArchiveInputs)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 2)
      (n.CapabilityRow
        (n.SharedInputs)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 3)
      (n.CapabilityRow
        (n.ImportLibraryInputs)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 4)
      (n.CapabilityRow
        (n.LibrarySearch)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 5)
      (n.CapabilityRow
        (n.Groups)
        (if windows
          (n.Unsupported (n.TargetMismatch))
          (n.Supported (n.Implemented)))
        "typelisp.native-link.capability.v1"
        (if windows
          ""
          "typelisp.runtime.v1")))
    (set!
      (array-ref capabilities 6)
      (n.CapabilityRow
        (n.WholeArchive)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 7)
      (n.CapabilityRow
        (n.StaticDynamicPreference)
        (if windows
          (n.Unsupported (n.TargetMismatch))
          (n.Supported (n.Implemented)))
        "typelisp.native-link.capability.v1"
        (if windows
          ""
          "typelisp.runtime.v1")))
    (set!
      (array-ref capabilities 8)
      (n.CapabilityRow
        (n.DefaultLibraries)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 9)
      (n.CapabilityRow
        (n.Directives)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 10)
      (n.CapabilityRow
        (n.Exports)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 11)
      (n.CapabilityRow
        (n.DefinitionFiles)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 12)
      (n.CapabilityRow
        (n.VersionMaps)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 13)
      (n.CapabilityRow
        (n.Resources)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 14)
      (n.CapabilityRow
        (n.Tls)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 15)
      (n.CapabilityRow
        (n.Ifunc)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 16)
      (n.CapabilityRow
        (n.Constructors)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 17)
      (n.CapabilityRow
        (n.Unwind)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 18)
      (n.CapabilityRow
        (n.Dwarf)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 19)
      (n.CapabilityRow
        (n.CodeView)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 20)
      (n.CapabilityRow
        (n.Relocations)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 21)
      (n.CapabilityRow
        (n.DelayLoad)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 22)
      (n.CapabilityRow
        (n.ExternalArguments)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 23)
      (n.CapabilityRow
        (n.RuntimeHelpers)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 24)
      (n.CapabilityRow
        (n.SystemImports)
        (if windows
          (n.Supported (n.Implemented))
          (n.Unsupported (n.TargetMismatch)))
        "typelisp.native-link.capability.v1"
        (if windows
          "typelisp.windows-system-imports.v1"
          "")))
    (set!
      (array-ref capabilities 25)
      (n.CapabilityRow
        (n.OutputRelocatable)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 26)
      (n.CapabilityRow
        (n.OutputFreestandingStatic)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 27)
      (n.CapabilityRow
        (n.OutputStatic)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 28)
      (n.CapabilityRow
        (n.OutputStaticPie)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 29)
      (n.CapabilityRow
        (n.OutputPie)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 30)
      (n.CapabilityRow
        (n.OutputArchive)
        (n.Supported (n.Implemented))
        "typelisp.native-link.capability.v1"
        "typelisp.runtime.v1"))
    (set!
      (array-ref capabilities 31)
      (n.CapabilityRow
        (n.OutputElfDso)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 32)
      (n.CapabilityRow
        (n.OutputPeDll)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 33)
      (n.CapabilityRow
        (n.OutputImportLibrary)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref capabilities 34)
      (n.CapabilityRow
        (n.OutputDynamic)
        (n.Unsupported (n.RequiresTargetConsumer))
        "typelisp.native-link.capability.v1"
        ""))
    (set!
      (array-ref hardening 0)
      (n.HardeningRow
        (n.PositionIndependent)
        (n.Off)
        "typelisp.native-link.hardening.v1"
        ""))
    (set!
      (array-ref hardening 1)
      (n.HardeningRow
        (n.AddressRandomization)
        (if windows
          (n.Forbidden)
          (n.Off))
        "typelisp.native-link.hardening.v1"
        ""))
    (set!
      (array-ref hardening 2)
      (n.HardeningRow
        (n.NoExecute)
        (n.Off)
        "typelisp.native-link.hardening.v1"
        ""))
    (set!
      (array-ref hardening 3)
      (n.HardeningRow
        (n.NonExecutableStack)
        (n.Off)
        "typelisp.native-link.hardening.v1"
        ""))
    (set!
      (array-ref hardening 4)
      (n.HardeningRow (n.Relro) (n.Off) "typelisp.native-link.hardening.v1" ""))
    (set!
      (array-ref hardening 5)
      (n.HardeningRow
        (n.ControlFlowGuard)
        (n.Off)
        "typelisp.native-link.hardening.v1"
        ""))
    (set!
      (array-ref hardening 6)
      (n.HardeningRow (n.Cet) (n.Off) "typelisp.native-link.hardening.v1" ""))
    (set!
      (array-ref hardening 7)
      (n.HardeningRow
        (n.EhContinuation)
        (n.Off)
        "typelisp.native-link.hardening.v1"
        ""))
    (set!
      (array-ref hardening 8)
      (n.HardeningRow
        (n.StackProtector)
        (n.Off)
        "typelisp.native-link.hardening.v1"
        ""))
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
      capabilities
      hardening)))