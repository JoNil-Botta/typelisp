;; Fake glibc/musl sysroots are in-memory bytes: no disk, compiler, linker,
;; libc installation or environment is consulted by these tests.
(import native_link_manifest_types as n)
(import native_link_manifest_codec as codec)
(import native_link_manifest_core as core)
(import native_link_manifest_wire as wire)
(import native_link_manifest_binary as binary)
(import native_link_manifest_binary_reader as reader)
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_linux_import as linux_import)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.serialize)
(import (serialize.serialize wire n.NativeToolchainProfile) as profile_schema)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)

(define (file
  [id : String]
  [role : t.LinuxFileRole]
  [root : String]
  [relative : String]) : t.LinuxImportFile
  (t.LinuxImportFile id role root relative))

(define (fake-files [musl : bool]) : (__tl_dyn-array t.LinuxImportFile)
  (let
    [lib : String
      (if musl
        "usr/lib/musl/lib/"
        "usr/lib/x86_64-linux-gnu/")]
    [gcc : String
      (if musl
        "lib/gcc/x86_64-linux-musl/13/"
        "lib/gcc/x86_64-linux-gnu/13/")]
    [files : (__tl_dyn-array t.LinuxImportFile)
      (__tl_make-array
        t.LinuxImportFile
        (if musl
          20
          21))]
    (set!
      (array-ref files 0)
      (file
        "crt1"
        (t.Crt1)
        "sysroot"
        (str_cat.str-cat (string.copy (& lib)) "crt1.o")))
    (set!
      (array-ref files 1)
      (file
        "scrt1"
        (t.Scrt1)
        "sysroot"
        (str_cat.str-cat (string.copy (& lib)) "Scrt1.o")))
    (set!
      (array-ref files 2)
      (file
        "rcrt1"
        (t.Rcrt1)
        "sysroot"
        (str_cat.str-cat (string.copy (& lib)) "rcrt1.o")))
    (set!
      (array-ref files 3)
      (file
        "crti"
        (t.Crti)
        "sysroot"
        (str_cat.str-cat (string.copy (& lib)) "crti.o")))
    (set!
      (array-ref files 4)
      (file
        "crtn"
        (t.Crtn)
        "sysroot"
        (str_cat.str-cat (string.copy (& lib)) "crtn.o")))
    (set!
      (array-ref files 5)
      (file
        "crtbegin"
        (t.CrtBegin)
        "gcc"
        (str_cat.str-cat (string.copy (& gcc)) "crtbegin.o")))
    (set!
      (array-ref files 6)
      (file
        "crtbegins"
        (t.CrtBeginS)
        "gcc"
        (str_cat.str-cat (string.copy (& gcc)) "crtbeginS.o")))
    (set!
      (array-ref files 7)
      (file
        "crtbegint"
        (t.CrtBeginT)
        "gcc"
        (str_cat.str-cat (string.copy (& gcc)) "crtbeginT.o")))
    (set!
      (array-ref files 8)
      (file
        "crtend"
        (t.CrtEnd)
        "gcc"
        (str_cat.str-cat (string.copy (& gcc)) "crtend.o")))
    (set!
      (array-ref files 9)
      (file
        "crtends"
        (t.CrtEndS)
        "gcc"
        (str_cat.str-cat (string.copy (& gcc)) "crtendS.o")))
    (set!
      (array-ref files 10)
      (file
        "libc-a"
        (t.LibcArchive)
        "sysroot"
        (str_cat.str-cat (string.copy (& lib)) "libc.a")))
    (set!
      (array-ref files 11)
      (file
        "libc-so"
        (t.LibcShared)
        "sysroot"
        (if musl
          (str_cat.str-cat (string.copy (& lib)) "libc.so")
          "lib/x86_64-linux-gnu/libc.so.6")))
    (set!
      (array-ref files 12)
      (file
        "libgcc"
        (t.Libgcc)
        "gcc"
        (str_cat.str-cat (string.copy (& gcc)) "libgcc.a")))
    (set!
      (array-ref files 13)
      (file
        "libgcc-eh"
        (t.LibgccEh)
        "gcc"
        (str_cat.str-cat (string.copy (& gcc)) "libgcc_eh.a")))
    (set!
      (array-ref files 14)
      (file
        "libgcc-s"
        (t.LibgccShared)
        "sysroot"
        (str_cat.str-cat (string.copy (& lib)) "libgcc_s.so.1")))
    (set!
      (array-ref files 15)
      (file
        "loader"
        (t.Loader)
        "sysroot"
        (if musl
          "lib/ld-musl-x86_64.so.1"
          "lib64/ld-linux-x86-64.so.2")))
    (set! (array-ref files 16) (file "as" (t.Assembler) "tools" "bin/as"))
    (set! (array-ref files 17) (file "ar" (t.Archiver) "tools" "bin/ar"))
    (set! (array-ref files 18) (file "ld" (t.Linker) "tools" "bin/ld"))
    (set! (array-ref files 19) (file "cc" (t.Driver) "tools" "bin/cc"))
    (unless
      musl
      (set!
        (array-ref files 20)
        (file
          "libc-nonshared"
          (t.LibcNonshared)
          "sysroot"
          "usr/lib/x86_64-linux-gnu/libc_nonshared.a")))
    files))

;; Rows are "<position>:<file-id>" tokens; S start, E end, D default, R runtime.
(define (rows [spec : (& s str)]) : (__tl_dyn-array t.LinuxModeRow)
  (let
    [length : i64 (string.string-length spec)]
    [count : i64 0]
    [start : i64 0]
    (for [i (iterator.range 0 length)]
      (when
        (= (cast (string.string-ref spec i) : i64) 58)
        (set! count (+ count 1))))
    (let
      [out : (__tl_dyn-array t.LinuxModeRow)
        (__tl_make-array t.LinuxModeRow count)]
      (for [k (iterator.range 0 count)]
        (let
          [stop : i64 (string.index-of-byte spec start (cast 32 : u8))]
          [end : i64
            (if (< stop 0)
              length
              stop)]
          [tag : i64 (cast (string.string-ref spec start) : i64)]
          ;; A trailing `?` marks an as-needed row.
          [as-needed : bool
            (= (cast (string.string-ref spec (- end 1)) : i64) 63)]
          (set!
            (array-ref out k)
            (t.LinuxModeRow
              (cond
                [(= tag 83) (n.StartupInput)]
                [(= tag 69) (n.EndInput)]
                [(= tag 68) (n.DefaultInput)]
                [else (n.RuntimeInput)])
              (string.substring
                spec
                (+ start 2)
                (-
                  end
                  (+
                    start
                    (if as-needed
                      3
                      2))))
              as-needed))
          (set! start (+ end 1))))
      out)))

(define (hardening) : (__tl_dyn-array n.HardeningRow)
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
    [out : (__tl_dyn-array n.HardeningRow) (__tl_make-array n.HardeningRow 9)]
    (for [i (iterator.range 0 9)]
      (set!
        (array-ref out i)
        (n.HardeningRow
          (clone.deep (array-ref features i))
          (n.Off)
          "typelisp.native-link.hardening.v1"
          "")))
    out))

(define (supported
  [kind : t.LinuxModeKind]
  [spec : (& s str)]
  [interpreter : (& i str)]
  [executable : bool]) : t.LinuxImportMode
  (t.LinuxImportMode
    kind
    (t.ModeSupported
      (t.LinuxModeSupport
        (rows spec)
        (if (> (string.string-length interpreter) 0)
          (t.LoaderFile "loader" (string.copy interpreter))
          (t.NoLinuxInterpreter))
        (if executable
          (n.RuntimeEntry "_start")
          (n.NoEntry))
        (hardening)))))

(define (loader-spelling [musl : bool]) : String
  (if musl
    "/lib/ld-musl-x86_64.so.1"
    "/lib64/ld-linux-x86-64.so.2"))

(define (fake-modes [musl : bool]) : (__tl_dyn-array t.LinuxImportMode)
  (let
    [dynamic-libc : String
      (if musl
        "D:loader"
        "D:libc-so D:libc-nonshared D:loader")]
    (__tl_make-array
      (supported (t.ModeRelocatable) "" "" false)
      (supported
        (t.ModeDynNonPie)
        (&
          (str_cat.str-cat
            "S:crt1 S:crti S:crtbegin "
            (string.copy (& dynamic-libc))
            " R:libgcc R:libgcc-s E:crtend E:crtn"))
        (loader-spelling musl)
        true)
      (supported
        (t.ModePie)
        (&
          (str_cat.str-cat
            "S:scrt1 S:crti S:crtbegins "
            (string.copy (& dynamic-libc))
            " R:libgcc R:libgcc-s E:crtends E:crtn"))
        (loader-spelling musl)
        true)
      (supported
        (t.ModeStatic)
        "S:crt1 S:crti S:crtbegint D:libc-a R:libgcc R:libgcc-eh R:libc-a E:crtend E:crtn"
        ""
        true)
      (supported
        (t.ModeStaticPie)
        "S:rcrt1 S:crti S:crtbegins D:libc-a R:libgcc R:libgcc-eh R:libc-a E:crtends E:crtn"
        ""
        true)
      (supported
        (t.ModeDso)
        (&
          (str_cat.str-cat
            "S:crti S:crtbegins "
            (string.copy (& dynamic-libc))
            " R:libgcc R:libgcc-s E:crtends E:crtn"))
        ""
        false))))

(define (all-modes) : (__tl_dyn-array t.LinuxModeKind)
  (__tl_make-array
    (t.ModeRelocatable)
    (t.ModeDynNonPie)
    (t.ModePie)
    (t.ModeStatic)
    (t.ModeStaticPie)
    (t.ModeDso)))

(define (evidence-row
  [kind : t.LinuxEvidenceKind]
  [supported? : bool]
  [cited : String]) : t.LinuxEvidenceRow
  (let
    [ids : (__tl_dyn-array String)
      (__tl_make-array
        String
        (if supported?
          1
          0))]
    (when supported? (set! (array-ref ids 0) cited))
    (t.LinuxEvidenceRow
      kind
      (if supported?
        (n.Supported (n.Implemented))
        (n.Unsupported (n.NotImplemented)))
      (if supported?
        (all-modes)
        (__tl_make-array t.LinuxModeKind 0))
      ids)))

(define (fake-request [musl : bool]) : t.LinuxImportRequest
  (let
    [roots : (__tl_dyn-array t.LinuxImportRoot)
      (__tl_make-array t.LinuxImportRoot 3)]
    [evidence : (__tl_dyn-array t.LinuxEvidenceRow)
      (__tl_make-array t.LinuxEvidenceRow 4)]
    (set! (array-ref roots 0) (t.LinuxImportRoot "sysroot" (t.SysrootRoot)))
    (set! (array-ref roots 1) (t.LinuxImportRoot "gcc" (t.CompilerRuntimeRoot)))
    (set! (array-ref roots 2) (t.LinuxImportRoot "tools" (t.ToolsRoot)))
    (set! (array-ref evidence 0) (evidence-row (t.TlsEvidence) true "libc-a"))
    (set!
      (array-ref evidence 1)
      (evidence-row (t.IfuncEvidence) (not musl) "libc-a"))
    (set!
      (array-ref evidence 2)
      (evidence-row (t.ConstructorEvidence) true "crtbegins"))
    (set!
      (array-ref evidence 3)
      (evidence-row (t.UnwindEvidence) true "libgcc-eh"))
    (t.LinuxImportRequest
      t.linux-import-schema-version
      (if musl
        "fake-musl"
        "fake-glibc")
      (cast 1 : u32)
      (n.LinuxX86_64)
      (if musl
        "x86_64-unknown-linux-musl"
        "x86_64-unknown-linux-gnu")
      (n.SysVAMD64)
      (if musl
        (t.LinuxMusl)
        (t.LinuxGlibc))
      (if musl
        (n.RuntimeVersion (cast 1 : u32) (cast 2 : u32) (cast 4 : u32))
        (n.RuntimeVersion (cast 2 : u32) (cast 17 : u32) (cast 0 : u32)))
      roots
      (fake-files musl)
      (fake-modes musl)
      evidence
      (__tl_make-array (n.ProfileSearchRoot "sysroot" "usr/lib"))
      (n.DebugPolicy (n.DwarfDebug) (n.NoBuildId) (n.NoPdb) true))))

(define (observed-kind [row : (& r t.LinuxImportFile)]) : t.LinuxObservedKind
  (match row.role
    [(t.DriverRuntimeLibrary)
      (if (string.contains (& row.relative) ".so")
        (t.ObservedSharedObject)
        (t.ObservedArchive))]
    [(or (t.LibcArchive) (t.LibcNonshared) (t.Libgcc) (t.LibgccEh))
      (t.ObservedArchive)]
    [(or (t.LibcShared) (t.LibgccShared) (t.Loader)) (t.ObservedSharedObject)]
    [(or (t.Assembler) (t.Archiver) (t.Linker) (t.Driver))
      (t.ObservedExecutable)]
    [_ (t.ObservedObject)]))

(define (observe
  [root : String]
  [relative : String]
  [kind : t.LinuxObservedKind]
  [content : String]) : t.LinuxFileObservation
  (let
    [data : byte_buf.ByteBuf (byte_buf.from-string content)]
    [size : u64 (cast (byte_buf.len (& data)) : u64)]
    (match (codec.digest-frame (byte_buf.as-bytes (& data)))
      [(codec.NativeDigest identity)
        (t.LinuxFileObservation root relative kind size identity)]
      [_ (string.tl_oob_abort)])))

;; The fake sysroot: each file's bytes are its family-tagged path.
(define (fake-binding [request : (& r t.LinuxImportRequest)] [host : (& h str)]) : t.LinuxImportBinding
  (let
    [count : i64 (array-length (& request.files))]
    [bindings : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding 3)]
    [observations : (__tl_dyn-array t.LinuxFileObservation)
      (__tl_make-array t.LinuxFileObservation count)]
    (for [i (iterator.range 0 3)]
      (set!
        (array-ref bindings i)
        (n.NativeRootBinding
          (string.copy (& (array-ref request.roots i).id))
          (str_cat.str-cat
            (string.copy host)
            "/"
            (string.copy (& (array-ref request.roots i).id))))))
    (for [i (iterator.range 0 count)]
      (let
        [row : (& r t.LinuxImportFile) (& (array-ref request.files i))]
        (set!
          (array-ref observations i)
          (observe
            (string.copy (& row.root-id))
            (string.copy (& row.relative))
            (observed-kind row)
            (str_cat.str-cat
              (string.copy (& request.target-triple))
              ":"
              (string.copy (& row.relative)))))))
    (t.LinuxImportBinding bindings observations)))

(define (run [request : (& r t.LinuxImportRequest)]) : t.LinuxImportOutcome
  (let
    [binding : t.LinuxImportBinding (fake-binding request "/opt/sysroot-a")]
    (linux_import.import-linux-profiles request (& binding))))

(define (imported [outcome : t.LinuxImportOutcome]) : t.LinuxImportResult
  (match outcome
    [(t.OkLinuxImport result) result]
    [(t.ErrLinuxImport error)
      (test.assert-true
        false
        (str_cat.str-cat "import rejected at " error.field ": " error.detail))
      (string.tl_oob_abort)]))

(define (rejected?
  [outcome : t.LinuxImportOutcome]
  [reason : t.LinuxImportReason]) : bool
  (match outcome
    [(t.ErrLinuxImport error)
      (t.eq-linux-import-reason (& error.reason) (& reason))]
    [_ false]))

(define (mode-bytes [result : (& r t.LinuxImportResult)] [mode : i64]) : (__tl_dyn-array
    u8)
  (match (& (array-ref result.modes mode).status)
    [(t.ModeProfile _ bytes _) (clone.deep (deref bytes))]
    [_ (__tl_make-array u8 0)]))

(define (mode-identity [result : (& r t.LinuxImportResult)] [mode : i64]) : (Array
    u8
    32)
  (match (& (array-ref result.modes mode).status)
    [(t.ModeProfile _ _ identity) identity.sha256]
    [_ (make-array u8 32)]))

(define (same-identity? [a : (Array u8 32)] [b : (Array u8 32)]) : bool
  (for [i (iterator.range 0 32)]
    (when (!= (array-ref a i) (array-ref b i)) (return false)))
  true)

(define (profile-modes?
  [result : (& r t.LinuxImportResult)]
  [prefix : (& s str)]) : bool
  (let
    [keys : (Array String 6)
      (array "relocatable" "dyn-nonpie" "pie" "static" "static-pie" "dso")]
    (when (!= (array-length (& result.modes)) 6) (return false))
    (for [i (iterator.range 0 6)]
      (let
        [ok : bool
          (match (& (array-ref result.modes i).status)
            [(t.ModeProfile profile _ _)
              (and
                (= (array-length (& profile.tools)) 4)
                (string.eq
                  (& profile.id)
                  (&
                    (str_cat.str-cat
                      (string.copy prefix)
                      "."
                      (string.copy (& (array-ref keys i))))))
                (= (array-length (& profile.outputs)) 1))]
            [_ false])]
        (when (not ok) (return false))))
    true))

(test
  linux-import-glibc-every-mode
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [result : t.LinuxImportResult (imported (run (& request)))]
    (test.assert-true
      (profile-modes? (& result) "fake-glibc")
      "every glibc mode, dyn-nonpie included, validates with its tool rows")))

(test
  linux-import-musl-every-mode
  (let
    [request : t.LinuxImportRequest (fake-request true)]
    [result : t.LinuxImportResult (imported (run (& request)))]
    (test.assert-true
      (profile-modes? (& result) "fake-musl")
      "every musl mode, dyn-nonpie included, validates with its tool rows")))

(test
  linux-import-tools-are-profile-tool-rows
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [result : t.LinuxImportResult (imported (run (& request)))]
    (match (& (array-ref result.modes 3).status)
      [(t.ModeProfile profile _ _)
        (test.assert-true
          (any? [i (iterator.range 0 (array-length (& profile.tools)))]
            (and
              (string.eq (& (array-ref profile.tools i).id) "as")
              (string.eq (& (array-ref profile.tools i).root-id) "tools")
              (match (array-ref profile.tools i).role
                [(n.AssemblerRole) true]
                [_ false])))
          "the assembler is a tool row beneath the tools root")
        (for [i (iterator.range 0 (array-length (& profile.files)))]
          (test.assert-false
            (string.eq (& (array-ref profile.files i).path.root-id) "tools")
            "tools never become profile file rows"))]
      [_ (test.assert-true false "static profile expected")])))

(test
  linux-import-dyn-nonpie-and-search-roots
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [result : t.LinuxImportResult (imported (run (& request)))]
    (match (& (array-ref result.modes 1).status)
      [(t.ModeProfile profile _ _)
        (test.assert-true
          (match (array-ref profile.outputs 0)
            [(n.DynamicExecutable) true]
            [_ false])
          "dyn-nonpie is the non-PIE dynamic executable output")
        (test.assert-true
          (match profile.interpreter
            [(n.ExplicitInterpreter _) true]
            [_ false])
          "a non-PIE dynamic executable names its loader")
        (test.assert-true
          (and
            (= (array-length (& profile.search-roots)) 1)
            (string.eq
              (& (array-ref profile.search-roots 0).relative)
              "usr/lib"))
          "default search roots reach the profile in order")]
      [_ (test.assert-true false "dyn-nonpie profile expected")])
    (test.assert-true
      (mode-supports? (& result) 1 (n.LibrarySearch))
      "declared search roots support library search")
    (test.assert-false
      (mode-supports? (& result) 0 (n.LibrarySearch))
      "a relocatable link searches no libraries")))

(test
  linux-import-dyn-nonpie-declared-unsupported
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    (set!
      (array-ref request.modes 1)
      (t.LinuxImportMode
        (t.ModeDynNonPie)
        (t.ModeUnsupported (n.RequiresTargetConsumer))))
    (let
      [result : t.LinuxImportResult (imported (run (& request)))]
      (test.assert-true
        (match (& (array-ref result.modes 1).status)
          [(t.ModeNotSupported
              (t.DeclaredUnsupported (n.RequiresTargetConsumer)))
            true]
          [_ false])
        "declared unsupported mode keeps its stable reason"))))

(test
  linux-import-codec-round-trip
  (let
    [request : t.LinuxImportRequest (fake-request true)]
    [result : t.LinuxImportResult (imported (run (& request)))]
    [limits : core.NativeLinkLimits (core.default-limits)]
    (for [mode (iterator.range 0 6)]
      (match (& (array-ref result.modes mode).status)
        [(t.ModeProfile profile bytes identity)
          (match (codec.profile-identity profile (& limits.wire))
            [(codec.NativeDigest again)
              (test.assert-true
                (same-identity? again.sha256 identity.sha256)
                "codec profile identity matches the import fingerprint")]
            [_ (test.assert-true false "profile identity failed")])
          (match (reader.decode bytes (binary.ProfileDocument) (& limits.wire))
            [(reader.Decoded decoded-tree)
              (match (profile_schema.decode (ann decoded-tree : wire.Value))
                [(profile_schema.Ok decoded)
                  (match (codec.encode-profile-record
                    (& decoded)
                    (& limits.wire))
                    [(codec.NativeBytes again)
                      (test.assert-true
                        (codec.bytes-equal? (& again) bytes)
                        "decoded profile re-encodes to identical canonical bytes")]
                    [_ (test.assert-true false "re-encode failed")])]
                [_ (test.assert-true false "profile schema decode failed")])]
            [_ (test.assert-true false "canonical profile bytes do not decode")])]
        [_ unit]))))

(test
  linux-import-as-needed-rows-round-trip-through-the-v2-frame
  (let
    [request : t.LinuxImportRequest
      (with-mode
        false
        2
        (supported
          (t.ModePie)
          "S:scrt1 S:crti S:crtbegins D:libc-so D:libc-nonshared D:loader? R:libgcc R:libgcc-s? E:crtends E:crtn"
          "/lib64/ld-linux-x86-64.so.2"
          true))]
    [result : t.LinuxImportResult (imported (run (& request)))]
    [limits : core.NativeLinkLimits (core.default-limits)]
    (match (& (array-ref result.modes 2).status)
      [(t.ModeProfile _ bytes _)
        (match (reader.decode bytes (binary.ProfileDocument) (& limits.wire))
          [(reader.Decoded tree)
            (match (profile_schema.decode (ann tree : wire.Value))
              [(profile_schema.Ok decoded)
                (test.assert-i64-eq
                  (cast decoded.schema-version : i64)
                  2
                  "as-needed rows live in the v2 profile schema")
                (for [i (iterator.range 0 (array-length (& decoded.inputs)))]
                  (let
                    [row : (& decoded n.ProfileInput)
                      (& (array-ref decoded.inputs i))]
                    (test.assert-true
                      (=
                        row.as-needed
                        (or
                          (string.eq (& row.file-id) "loader")
                          (string.eq (& row.file-id) "libgcc-s")))
                      "decoded rows keep exactly their as-needed state")))
                (match (codec.encode-profile-record (& decoded) (& limits.wire))
                  [(codec.NativeBytes again)
                    (test.assert-true
                      (codec.bytes-equal? (& again) bytes)
                      "the decoded profile re-encodes to identical bytes")]
                  [_ (test.assert-true false "re-encode failed")])]
              [_ (test.assert-true false "profile schema decode failed")])]
          [_ (test.assert-true false "profile bytes do not decode")])]
      [_ (test.assert-true false "the as-needed PIE mode is sealed")])))

(test
  linux-import-host-root-independent
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [a : t.LinuxImportBinding (fake-binding (& request) "/opt/sysroot-a")]
    [b : t.LinuxImportBinding (fake-binding (& request) "/srv/elsewhere/b")]
    [left : t.LinuxImportResult
      (imported (linux_import.import-linux-profiles (& request) (& a)))]
    [right : t.LinuxImportResult
      (imported (linux_import.import-linux-profiles (& request) (& b)))]
    (for [mode (iterator.range 0 6)]
      (test.assert-true
        (codec.bytes-equal?
          (& (mode-bytes (& left) mode))
          (& (mode-bytes (& right) mode)))
        "host root spelling never reaches canonical profile bytes"))))

(test
  linux-import-identity-tracks-bytes-order-mode-capability
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [base : t.LinuxImportResult (imported (run (& request)))]
    [binding : t.LinuxImportBinding (fake-binding (& request) "/opt/sysroot-a")]
    (set!
      (array-ref binding.observations 3)
      (observe
        "sysroot"
        "usr/lib/x86_64-linux-gnu/crti.o"
        (t.ObservedObject)
        "mutated crti bytes"))
    (let
      [mutated : t.LinuxImportResult
        (imported (linux_import.import-linux-profiles (& request) (& binding)))]
      (test.assert-false
        (same-identity?
          (mode-identity (& base) 3)
          (mode-identity (& mutated) 3))
        "changing selected bytes changes identity"))
    (test.assert-false
      (same-identity? (mode-identity (& base) 3) (mode-identity (& base) 4))
      "each mode has its own identity")
    (let
      [reordered : t.LinuxImportRequest (clone.deep request)]
      (set!
        (array-ref reordered.modes 3)
        (supported
          (t.ModeStatic)
          "E:crtend E:crtn S:crt1 S:crti S:crtbegint D:libc-a R:libgcc R:libgcc-eh R:libc-a"
          ""
          true))
      (test.assert-false
        (same-identity?
          (mode-identity (& base) 3)
          (mode-identity (& (imported (run (& reordered)))) 3))
        "changing row order changes identity"))
    (let
      [narrowed : t.LinuxImportRequest (clone.deep request)]
      (set!
        (array-ref narrowed.evidence 0)
        (evidence-row (t.TlsEvidence) false ""))
      (test.assert-false
        (same-identity?
          (mode-identity (& base) 3)
          (mode-identity (& (imported (run (& narrowed)))) 3))
        "changing a capability row changes identity"))))

(define (rejects-request?
  [request : t.LinuxImportRequest]
  [reason : t.LinuxImportReason]) : bool
  (rejected? (run (& request)) reason))

(define (with-mode [musl : bool] [index : i64] [mode : t.LinuxImportMode]) : t.LinuxImportRequest
  (let
    [request : t.LinuxImportRequest (fake-request musl)]
    (set! (array-ref request.modes index) mode)
    request))

(test
  linux-import-as-needed-rows-are-shared-objects-and-sealed
  (let
    [pie : String
      "S:scrt1 S:crti S:crtbegins D:libc-so D:libc-nonshared D:loader? R:libgcc R:libgcc-s? E:crtends E:crtn"]
    [base : t.LinuxImportResult (imported (run (& (fake-request false))))]
    [needed : t.LinuxImportResult
      (imported
        (run
          (&
            (with-mode
              false
              2
              (supported (t.ModePie) (& pie) "/lib64/ld-linux-x86-64.so.2" true)))))]
    (test.assert-false
      (same-identity? (mode-identity (& base) 2) (mode-identity (& needed) 2))
      "the as-needed state is part of the sealed profile")
    (test.assert-true
      (rejects-request?
        (with-mode
          false
          2
          (supported
            (t.ModePie)
            "S:scrt1 S:crti S:crtbegins D:libc-so D:libc-nonshared? D:loader R:libgcc R:libgcc-s E:crtends E:crtn"
            "/lib64/ld-linux-x86-64.so.2"
            true))
        (t.InvalidMode))
      "an archive row is never as-needed")
    (test.assert-true
      (rejects-request?
        (with-mode
          false
          2
          (supported
            (t.ModePie)
            "S:scrt1? S:crti S:crtbegins D:libc-so D:libc-nonshared D:loader R:libgcc R:libgcc-s E:crtends E:crtn"
            "/lib64/ld-linux-x86-64.so.2"
            true))
        (t.InvalidMode))
      "an object row is never as-needed")))

(test
  linux-import-rejects-target-and-family-mixing
  (let
    [windows : t.LinuxImportRequest (fake-request false)]
    [abi : t.LinuxImportRequest (fake-request false)]
    [triple : t.LinuxImportRequest (fake-request false)]
    [loader : t.LinuxImportRequest (fake-request false)]
    [nonshared : t.LinuxImportRequest (fake-request true)]
    [schema : t.LinuxImportRequest (fake-request false)]
    (set! windows.target (n.WindowsX86_64))
    (set! abi.abi (n.WindowsAMD64))
    (set! triple.target-triple "x86_64-unknown-linux-musl")
    (set! (array-ref loader.files 15).relative "lib/ld-musl-x86_64.so.1")
    (set!
      (array-ref nonshared.files 19)
      (file
        "libc-nonshared"
        (t.LibcNonshared)
        "sysroot"
        "usr/lib/musl/lib/libc_nonshared.a"))
    (set! schema.schema-version (cast 3 : u32))
    (test.assert-true
      (rejects-request? windows (t.InvalidTarget))
      "non-Linux target is rejected")
    (test.assert-true
      (rejects-request? abi (t.InvalidTarget))
      "non-SysV ABI is rejected")
    (test.assert-true
      (rejects-request? triple (t.MixedRuntimeFamily))
      "glibc with the musl triple is mixed")
    (test.assert-true
      (rejects-request? loader (t.MixedRuntimeFamily))
      "glibc with the musl loader leaf is mixed")
    (test.assert-true
      (rejects-request? nonshared (t.MixedRuntimeFamily))
      "libc_nonshared under musl is mixed")
    (test.assert-true
      (rejects-request? schema (t.UnknownSchemaVersion))
      "unknown request schema version is rejected")))

(test
  linux-import-rejects-row-schedule-errors
  (test.assert-true
    (rejects-request?
      (with-mode
        false
        2
        (supported
          (t.ModePie)
          "S:scrt1 S:crtbegins D:libc-so D:libc-nonshared D:loader R:libgcc R:libgcc-s E:crtends E:crtn"
          "/lib64/ld-linux-x86-64.so.2"
          true))
      (t.MissingRow))
    "missing crti is rejected")
  (test.assert-true
    (rejects-request?
      (with-mode
        false
        2
        (supported
          (t.ModePie)
          "S:crti S:scrt1 S:crtbegins D:libc-so D:libc-nonshared D:loader R:libgcc R:libgcc-s E:crtends E:crtn"
          "/lib64/ld-linux-x86-64.so.2"
          true))
      (t.SwappedRow))
    "swapped startup rows are rejected")
  (test.assert-true
    (rejects-request?
      (with-mode
        true
        3
        (supported
          (t.ModeStatic)
          "S:crt1 S:crti S:crti S:crtbegint D:libc-a R:libgcc R:libgcc-eh R:libc-a E:crtend E:crtn"
          ""
          true))
      (t.DuplicateRow))
    "duplicate CRT row is rejected")
  (test.assert-true
    (rejects-request?
      (with-mode
        true
        4
        (supported
          (t.ModeStaticPie)
          "S:rcrt1 S:crti S:crtbegins D:libc-a R:libgcc-eh R:libc-a E:crtends E:crtn"
          ""
          true))
      (t.MissingRow))
    "missing runtime row is rejected")
  (test.assert-true
    (rejects-request?
      (with-mode
        true
        4
        (supported
          (t.ModeStaticPie)
          "S:rcrt1 S:crti S:crtbegins D:libc-a R:libgcc R:libgcc-s R:libc-a E:crtends E:crtn"
          ""
          true))
      (t.MissingRow))
    "a dynamic runtime row cannot stand in for libgcc_eh")
  (test.assert-true
    (rejects-request?
      (with-mode
        false
        2
        (supported
          (t.ModePie)
          "S:scrt1 S:crti S:crtbegins D:libc-so D:libc-nonshared D:loader R:libgcc R:libgcc-s E:crtends E:crtn"
          ""
          true))
      (t.InvalidInterpreter))
    "dynamic executable without loader is rejected")
  (let
    [spellings : (Array String 4)
      (array
        "lib64/ld-linux-x86-64.so.2"
        "/lib64/../lib/ld-linux-x86-64.so.2"
        "/lib64/libc.so.6"
        "/")]
    (for [i (iterator.range 0 4)]
      (test.assert-true
        (rejects-request?
          (with-mode
            false
            2
            (supported
              (t.ModePie)
              "S:scrt1 S:crti S:crtbegins D:libc-so D:libc-nonshared D:loader R:libgcc R:libgcc-s E:crtends E:crtn"
              (& (array-ref spellings i))
              true))
          (t.InvalidInterpreter))
        "the interpreter spelling is an absolute normalized loader path")))
  (test.assert-true
    (rejects-request?
      (with-mode
        false
        5
        (supported
          (t.ModeDso)
          "S:crti S:crtbegins D:libc-so D:libc-nonshared R:libgcc R:libgcc-s E:crtends E:crtn"
          ""
          false))
      (t.MissingRow))
    "glibc dynamic default rows need the loader for __tls_get_addr")
  (test.assert-true
    (rejects-request?
      (with-mode
        false
        3
        (supported
          (t.ModeStatic)
          "S:crt1 S:crti S:crtbegint D:libc-a R:libgcc R:libgcc-eh E:crtend E:crtn"
          ""
          true))
      (t.MissingRow))
    "static runtime rows repeat libc.a after libgcc_eh")
  (test.assert-true
    (rejects-request?
      (with-mode
        false
        3
        (supported
          (t.ModeStatic)
          "S:crt1 S:crti S:crtbegint D:libc-a D:libm-a R:libgcc R:libgcc-eh R:libc-a E:crtend E:crtn"
          ""
          true))
      (t.UndeclaredRow))
    "row naming an undeclared file is rejected")
  (test.assert-true
    (rejects-request?
      (with-mode false 3 (supported (t.ModeStatic) "" "" true))
      (t.EmptySupportedMode))
    "supported linking mode without rows is rejected")
  (let
    [twice : t.LinuxImportRequest (fake-request false)]
    (set!
      (array-ref twice.files 19)
      (file
        "crti-again"
        (t.Crti)
        "sysroot"
        "usr/lib/x86_64-linux-gnu/alt/crti.o"))
    (test.assert-true
      (rejects-request? twice (t.DuplicateRow))
      "a role selected twice is rejected")))

(test
  linux-import-rejects-path-evidence-and-observation-errors
  (let
    [traversal : t.LinuxImportRequest (fake-request false)]
    [ifunc : t.LinuxImportRequest (fake-request true)]
    [unbacked : t.LinuxImportRequest (fake-request false)]
    [hardened : t.LinuxImportRequest (fake-request false)]
    [request : t.LinuxImportRequest (fake-request false)]
    (set! (array-ref traversal.files 0).relative "usr/lib/../../etc/crt1.o")
    (set!
      (array-ref ifunc.evidence 1)
      (evidence-row (t.IfuncEvidence) true "libc-a"))
    (set!
      (array-ref unbacked.evidence 0)
      (t.LinuxEvidenceRow
        (t.TlsEvidence)
        (n.Supported (n.Implemented))
        (all-modes)
        (__tl_make-array String 0)))
    (let
      [rows-h : (__tl_dyn-array n.HardeningRow) (hardening)]
      (set! (array-ref rows-h 0).requirement (n.Required))
      (set! (array-ref rows-h 0).helper-id "typelisp.glibc-runtime.v1")
      (set!
        (array-ref hardened.modes 3)
        (t.LinuxImportMode
          (t.ModeStatic)
          (t.ModeSupported
            (t.LinuxModeSupport
              (rows
                "S:crt1 S:crti S:crtbegint D:libc-a R:libgcc R:libgcc-eh R:libc-a E:crtend E:crtn")
              (t.NoLinuxInterpreter)
              (n.RuntimeEntry "_start")
              rows-h)))))
    (test.assert-true
      (rejects-request? traversal (t.PathTraversal))
      "lexical traversal is rejected")
    (test.assert-true
      (rejects-request? ifunc (t.InvalidEvidence))
      "musl IFUNC cannot be supported")
    (test.assert-true
      (rejects-request? unbacked (t.MissingEvidence))
      "supported capability without evidence is rejected")
    (test.assert-true
      (rejects-request? hardened (t.ProfileInvalid))
      "core validation rejects unattested required hardening")
    (let
      [mutated : t.LinuxImportBinding (fake-binding (& request) "/opt/a")]
      [extra : t.LinuxImportBinding (fake-binding (& request) "/opt/a")]
      [observations : (__tl_dyn-array t.LinuxFileObservation)
        (__tl_make-array
          t.LinuxFileObservation
          (+ (array-length (& mutated.observations)) 1))]
      (for [i (iterator.range 0 (array-length (& extra.observations)))]
        (set!
          (array-ref observations i)
          (clone.deep (array-ref extra.observations i))))
      (set!
        (array-ref observations (array-length (& extra.observations)))
        (observe
          "sysroot"
          "usr/lib/x86_64-linux-gnu/crt1.o"
          (t.ObservedObject)
          "crt1 bytes changed between observations"))
      (set! mutated.observations observations)
      (test.assert-true
        (rejected?
          (linux_import.import-linux-profiles (& request) (& mutated))
          (t.ContentMutation))
        "disagreeing observations of one file are content mutation"))
    (let
      [symlink : t.LinuxImportBinding (fake-binding (& request) "/opt/a")]
      (set! (array-ref symlink.observations 15).kind (t.ObservedSymlink))
      (test.assert-true
        (rejected?
          (linux_import.import-linux-profiles (& request) (& symlink))
          (t.ObservationMismatch))
        "a symlink observation never agrees with a selected file"))
    (let
      [missing : t.LinuxImportBinding (fake-binding (& request) "/opt/a")]
      (set! (array-ref missing.observations 0).relative "usr/lib/other/crt1.o")
      (test.assert-true
        (rejected?
          (linux_import.import-linux-profiles (& request) (& missing))
          (t.MissingObservation))
        "a selected file without an observation is rejected"))
    (let
      [unbound : t.LinuxImportBinding (fake-binding (& request) "/opt/a")]
      (set! (array-ref unbound.roots 1).root-id "sysroot")
      (test.assert-true
        (rejected?
          (linux_import.import-linux-profiles (& request) (& unbound))
          (t.UnboundRoot))
        "every root is bound exactly once"))))

(define (capability
  [profile : (& p n.NativeToolchainProfile)]
  [kind : n.CapabilityKind]) : bool
  (for [i (iterator.range 0 (array-length (& profile.capabilities)))]
    (let
      [row : (& p n.CapabilityRow) (& (array-ref profile.capabilities i))]
      (when
        (=
          (core.capability-index (& row.kind))
          (core.capability-index (& kind)))
        (return
          (match row.support
            [(n.Supported _) true]
            [_ false])))))
  false)

(define (mode-supports?
  [result : (& r t.LinuxImportResult)]
  [mode : i64]
  [kind : n.CapabilityKind]) : bool
  (match (& (array-ref result.modes mode).status)
    [(t.ModeProfile profile _ _) (capability profile kind)]
    [_ false]))

(test
  linux-import-evidence-is-per-mode
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [result : t.LinuxImportResult (imported (run (& request)))]
    (test.assert-true
      (mode-supports? (& result) 3 (n.Tls))
      "TLS evidence citing libc.a supports static")
    (test.assert-false
      (mode-supports? (& result) 2 (n.Tls))
      "TLS evidence citing only libc.a never supports pie")
    (test.assert-false
      (mode-supports? (& result) 5 (n.Tls))
      "TLS evidence citing only libc.a never supports dso")
    (test.assert-false
      (mode-supports? (& result) 3 (n.Constructors))
      "constructor evidence citing crtbeginS never supports static")
    (test.assert-true
      (mode-supports? (& result) 4 (n.Constructors))
      "constructor evidence citing crtbeginS supports static-pie")))

(test
  linux-import-evidence-names-its-modes
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [unnamed : t.LinuxImportRequest (fake-request false)]
    ;; IFUNC through libc.a holds for static only, not static-pie.
    (set! (array-ref request.evidence 1).modes (__tl_make-array (t.ModeStatic)))
    (set!
      (array-ref unnamed.evidence 1).modes
      (__tl_make-array t.LinuxModeKind 0))
    (let
      [result : t.LinuxImportResult (imported (run (& request)))]
      (test.assert-true
        (mode-supports? (& result) 3 (n.Ifunc))
        "IFUNC evidence naming static supports static")
      (test.assert-false
        (mode-supports? (& result) 4 (n.Ifunc))
        "IFUNC evidence never extends to static-pie, although it cites libc.a"))
    (test.assert-true
      (rejects-request? unnamed (t.MissingEvidence))
      "supported evidence naming no mode is rejected")))

(test
  linux-import-rejects-root-role-mixing
  (let
    [two-sysroots : t.LinuxImportRequest (fake-request false)]
    [roots : (__tl_dyn-array t.LinuxImportRoot)
      (__tl_make-array t.LinuxImportRoot 4)]
    [misplaced : t.LinuxImportRequest (fake-request false)]
    (for [i (iterator.range 0 3)]
      (set! (array-ref roots i) (clone.deep (array-ref two-sysroots.roots i))))
    (set! (array-ref roots 3) (t.LinuxImportRoot "sysroot-b" (t.SysrootRoot)))
    (set! two-sysroots.roots roots)
    (set! (array-ref two-sysroots.files 3).root-id "sysroot-b")
    (set! (array-ref misplaced.files 12).root-id "sysroot")
    (test.assert-true
      (rejects-request? two-sysroots (t.InvalidRoot))
      "CRT files from two sysroots are rejected")
    (test.assert-true
      (rejects-request? misplaced (t.InvalidFile))
      "libgcc outside the compiler runtime root is rejected")))

;; Alpine ships usr/lib/libc.so as a symlink to the loader, so only the
;; loader file is selected and it is the musl default shared row.
(test
  linux-import-musl-alpine-loader-is-libc
  (let
    [request : t.LinuxImportRequest (fake-request true)]
    [files : (__tl_dyn-array t.LinuxImportFile)
      (__tl_make-array t.LinuxImportFile (- (array-length (& request.files)) 1))]
    [next : i64 0]
    (for [i (iterator.range 0 (array-length (& request.files)))]
      (unless
        (string.eq (& (array-ref request.files i).id) "libc-so")
        (set! (array-ref files next) (clone.deep (array-ref request.files i)))
        (set! next (+ next 1))))
    (set! request.files files)
    (let
      [result : t.LinuxImportResult (imported (run (& request)))]
      (test.assert-true
        (profile-modes? (& result) "fake-musl")
        "an Alpine musl sysroot without a regular libc.so imports")
      (match (& (array-ref result.modes 2).status)
        [(t.ModeProfile profile _ _)
          (for [i (iterator.range 0 (array-length (& profile.inputs)))]
            (when
              (match (array-ref profile.inputs i).position
                [(n.DefaultInput) true]
                [_ false])
              (test.assert-true
                (string.eq (& (array-ref profile.inputs i).file-id) "loader")
                "the musl loader is the pie default shared row")))]
        [_ (test.assert-true false "musl pie profile expected")]))))

(test
  linux-import-rejects-unselected-observation
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [binding : t.LinuxImportBinding (fake-binding (& request) "/opt/a")]
    [count : i64 (array-length (& binding.observations))]
    [observations : (__tl_dyn-array t.LinuxFileObservation)
      (__tl_make-array t.LinuxFileObservation (+ count 1))]
    (for [i (iterator.range 0 count)]
      (set!
        (array-ref observations i)
        (clone.deep (array-ref binding.observations i))))
    (set!
      (array-ref observations count)
      (observe
        "sysroot"
        "usr/lib/x86_64-linux-gnu/libm.a"
        (t.ObservedArchive)
        "an unselected archive"))
    (set! binding.observations observations)
    (test.assert-true
      (rejected?
        (linux_import.import-linux-profiles (& request) (& binding))
        (t.ObservationMismatch))
      "an observation that matches no selected file is rejected")))

;; The glibc request with one more driver runtime library file and its
;; static-mode rows replaced by `spec`.
(define (with-runtime-library [relative : String] [spec : (& s str)]) : t.LinuxImportRequest
  (let
    [request : t.LinuxImportRequest (fake-request false)]
    [count : i64 (array-length (& request.files))]
    [files : (__tl_dyn-array t.LinuxImportFile)
      (__tl_make-array t.LinuxImportFile (+ count 1))]
    (for [i (iterator.range 0 count)]
      (set! (array-ref files i) (clone.deep (array-ref request.files i))))
    (set!
      (array-ref files count)
      (file "libatomic" (t.DriverRuntimeLibrary) "gcc" relative))
    (set! request.files files)
    (set! (array-ref request.modes 3) (supported (t.ModeStatic) spec "" true))
    request))

(test
  linux-import-admits-allowlisted-driver-runtime-libraries
  (let
    [static : String
      "S:crt1 S:crti S:crtbegint D:libc-a R:libgcc R:libgcc-eh R:libatomic R:libc-a E:crtend E:crtn"]
    (test.assert-true
      (profile-modes?
        (&
          (imported
            (run
              (&
                (with-runtime-library
                  "lib/gcc/x86_64-linux-gnu/13/libatomic.a"
                  (& static))))))
        "fake-glibc")
      "an allowlisted runtime archive is a static runtime row")
    (test.assert-true
      (rejects-request?
        (with-runtime-library "lib/gcc/x86_64-linux-gnu/13/libfoo.a" (& static))
        (t.InvalidFile))
      "a library outside the allowlist is rejected")
    (test.assert-true
      (rejects-request?
        (with-runtime-library
          "lib/gcc/x86_64-linux-gnu/13/libatomic.so.1"
          (& static))
        (t.InvalidMode))
      "a static link admits only archive runtime libraries")
    (test.assert-true
      (rejects-request?
        (with-runtime-library
          "lib/gcc/x86_64-linux-gnu/13/libatomic.a"
          "S:crt1 S:libatomic S:crti S:crtbegint D:libc-a R:libgcc R:libgcc-eh R:libc-a E:crtend E:crtn")
        (t.SwappedRow))
      "a runtime library is only a runtime row")))