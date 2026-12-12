;# Pure no-execution import of an explicit x86-64 MSVC/UCRT inventory (#7512).
;# Validates the selected toolset/SDK files, versions and CRT modes, then emits
;# one validated profile per CRT mode and output: console, wide console,
;# Windows-subsystem, wide Windows-subsystem and DLL. Every profile carries the
;# three separately typed CRT roles of its mode: the always-static startup
;# library, vcruntime and UCRT.
(import native_link_manifest_types as n)
(import native_link_manifest_core as core)
(import native_link_manifest_profiles as profiles)
(import toolchain_profile_admit as admit)
(import toolchain_profile_windows_import_types as t)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)

(define max-roots : i64
  8)
(define max-files : i64
  32)
(define max-text-bytes : i64
  256)
(define output-count : i64
  5)

;; Role indices: 0..3 startup, 4..7 vcruntime, 8..11 UCRT (mode order MD,
;; MDd, MT, MTd), 12 kernel32, 13..16 compiler, linker, archiver, assembler.
(define role-count : i64
  17)
(define first-tool-role : i64
  13)

(defenum Check
  (OkCheck)
  (ErrCheck t.WindowsImportError))

(define (fail
  [reason : t.WindowsImportReason]
  [field : String]
  [detail : String]) : Check
  (ErrCheck (t.WindowsImportError reason field detail)))

(define (with-id [text : String] [id : (& s str)]) : String
  (str_cat.str-cat text ": " (string.copy id)))

(define (mode-index [mode : (& m t.WindowsCrtMode)]) : i64
  (match mode
    [(t.CrtMd) 0]
    [(t.CrtMdd) 1]
    [(t.CrtMt) 2]
    [(t.CrtMtd) 3]))

(define (mode-of [index : i64]) : t.WindowsCrtMode
  (cond
    [(= index 0) (t.CrtMd)]
    [(= index 1) (t.CrtMdd)]
    [(= index 2) (t.CrtMt)]
    [else (t.CrtMtd)]))

;: Stable lowercase key of a CRT mode (`md`, `mdd`, `mt`, `mtd`).
(define (mode-key [index : i64]) : String
  (cond [(= index 0) "md"] [(= index 1) "mdd"] [(= index 2) "mt"] [else "mtd"]))

(define (role-index [role : (& r t.WindowsFileRole)]) : i64
  (match role
    [(t.CrtStartupLib mode) (mode-index (& mode))]
    [(t.VcruntimeLib mode) (+ 4 (mode-index (& mode)))]
    [(t.UcrtLib mode) (+ 8 (mode-index (& mode)))]
    [(t.Kernel32Lib) 12]
    [(t.CompilerTool) 13]
    [(t.LinkerTool) 14]
    [(t.ArchiverTool) 15]
    [(t.AssemblerTool) 16]))

;: The documented three-role CRT library stems and the SDK kernel32 stem.
(define library-stems : (Array String 13)
  (array
    "msvcrt"
    "msvcrtd"
    "libcmt"
    "libcmtd"
    "vcruntime"
    "vcruntimed"
    "libvcruntime"
    "libvcruntimed"
    "ucrt"
    "ucrtd"
    "libucrt"
    "libucrtd"
    "kernel32"))

;: The tool leaf stem of role `role` (13..16) in `family`.
(define (tool-stem [role : i64] [llvm : bool]) : String
  (cond
    [(= role 13)
      (if llvm
        "clang-cl"
        "cl")]
    [(= role 14)
      (if llvm
        "lld-link"
        "link")]
    [(= role 15)
      (if llvm
        "llvm-lib"
        "lib")]
    [else
      (if llvm
        "llvm-ml"
        "ml64")]))

;: Root role index (0 VC lib, 1 UCRT lib, 2 UM lib, 3 tools) of a file role.
(define (role-root [role : i64]) : i64
  (cond [(< role 8) 0] [(< role 12) 1] [(= role 12) 2] [else 3]))

(define (root-role-index [role : (& r t.WindowsRootRole)]) : i64
  (match role
    [(t.VcLibRoot) 0]
    [(t.UcrtLibRoot) 1]
    [(t.UmLibRoot) 2]
    [(t.ToolRoot) 3]))

;: ASCII-lowercase copy; Windows file names compare case-insensitively.
(define (lower [text : (& s str)]) : String
  (let
    [out : byte_buf.ByteBuf (byte_buf.new)]
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c : i64 (cast (string.string-ref text i) : i64)]
        (set!
          out
          (byte_buf.push
            out
            (cast
              (if (and (>= c 65) (<= c 90))
                (+ c 32)
                c)
              : u8)))))
    (byte_buf.to-string out)))

;: Whether leaf `name` spells `stem` plus `suffix`, or also `stem` alone when
;: `bare` (host tools on non-Windows hosts carry no `.exe`).
(define (leaf-names?
  [name : (& str)]
  [stem : (& str)]
  [suffix : (& str)]
  [bare : bool]) : bool
  (let
    [folded : String (lower name)]
    (or
      (string.eq
        (& folded)
        (& (str_cat.str-cat (string.copy stem) (string.copy suffix))))
      (and bare (string.eq (& folded) stem)))))

;; A version is 2..4 dot-separated decimal fields of 1..9 digits without
;; leading zeros. Returns the field count, or -1 when malformed.
(define (parse-version [text : (& s str)] [fields : (&mut f (Array i64 4))]) : i64
  (let
    [length : i64 (string.string-length text)]
    [count : i64 0]
    [digits : i64 0]
    [value : i64 0]
    [leading-zero : bool false]
    (when (or (= length 0) (> length 64)) (return -1))
    (for [i (iterator.range 0 (+ length 1))]
      (let
        [c : i64
          (if (= i length)
            46
            (cast (string.string-ref text i) : i64))]
        (cond
          [(and (>= c 48) (<= c 57))
            (when (or leading-zero (= digits 9)) (return -1))
            (when (and (= digits 0) (= c 48)) (set! leading-zero true))
            (set! value (+ (* value 10) (- c 48)))
            (set! digits (+ digits 1))]
          [(= c 46)
            (when (or (= digits 0) (= count 4)) (return -1))
            (set! (array-ref (deref fields) count) value)
            (set! count (+ count 1))
            (set! digits 0)
            (set! value 0)
            (set! leading-zero false)]
          [else (return -1)])))
    (if (< count 2)
      -1
      count)))

;: Whether `text` is a strict dotted-decimal version.
(define (version? [text : (& s str)]) : bool
  (let
    [fields : (Array i64 4) (make-array i64 4)]
    (> (parse-version text (&mut fields)) 0)))

(define (file-index [request : (& r t.WindowsImportRequest)] [id : (& s str)]) : i64
  (for [i (iterator.range 0 (array-length (& request.files)))]
    (when (string.eq (& (array-ref request.files i).id) id) (return i)))
  -1)

(define (root-index [request : (& r t.WindowsImportRequest)] [id : (& s str)]) : i64
  (for [i (iterator.range 0 (array-length (& request.roots)))]
    (when (string.eq (& (array-ref request.roots i).id) id) (return i)))
  -1)

;; Toolset 14.x, SDK 10.0.x.y, and the UCRT taken from that same SDK. The two
;; version strings are otherwise unrelated and never compared to each other.
(define (check-header
  [request : (& r t.WindowsImportRequest)]
  [floor : (&mut f n.RuntimeVersion)]) : Check
  (when
    (!= request.schema-version t.windows-import-schema-version)
    (return
      (fail
        (t.UnknownSchemaVersion)
        "request.schema-version"
        "only windows import schema v1 is defined")))
  (when
    (or
      (> (array-length (& request.roots)) max-roots)
      (> (array-length (& request.files)) max-files)
      (> (array-length (& request.modes)) 4)
      (> (array-length (& request.evidence)) 4)
      (> (string.string-length (& request.profile-id)) max-text-bytes))
    (return
      (fail (t.LimitExceeded) "request" "request rows exceed the import bounds")))
  (when
    (not (core.id? (& request.profile-id)))
    (return
      (fail
        (t.InvalidFile)
        "request.profile-id"
        "profile id is not an identifier")))
  (let
    [toolset : (Array i64 4) (make-array i64 4)]
    [sdk : (Array i64 4) (make-array i64 4)]
    [toolset-count : i64
      (parse-version (& request.toolset-version) (&mut toolset))]
    [sdk-count : i64 (parse-version (& request.sdk-version) (&mut sdk))]
    (when
      (or
        (< toolset-count 3)
        (< sdk-count 4)
        (not (version? (& request.ucrt-version))))
      (return
        (fail
          (t.InvalidVersion)
          "request.versions"
          "toolset needs 3 and SDK 4 strict dotted-decimal fields")))
    (when
      (or
        (!= (array-ref toolset 0) 14)
        (!= (array-ref sdk 0) 10)
        (!= (array-ref sdk 1) 0)
        (not (string.eq (& request.ucrt-version) (& request.sdk-version))))
      (return
        (fail
          (t.VersionConflict)
          "request.versions"
          "requires a v14x toolset and a Windows 10/11 SDK whose UCRT is the selected SDK")))
    (set!
      (deref floor)
      (n.RuntimeVersion
        (cast (array-ref toolset 0) : u32)
        (cast (array-ref toolset 1) : u32)
        (cast (array-ref toolset 2) : u32))))
  (OkCheck))

(define (check-roots
  [request : (& r t.WindowsImportRequest)]
  [binding : (& b t.WindowsImportBinding)]) : Check
  (when
    (> (array-length (& binding.roots)) max-roots)
    (return
      (fail (t.LimitExceeded) "binding.roots" "root bindings exceed the bound")))
  (let
    [counts : (Array i64 4) (make-array i64 4)]
    (for [i (iterator.range 0 (array-length (& request.roots)))]
      (let
        [root : (& r t.WindowsImportRoot) (& (array-ref request.roots i))]
        [kind : i64 (root-role-index (& root.role))]
        [bound : i64 0]
        (set! (array-ref counts kind) (+ (array-ref counts kind) 1))
        (when
          (or
            (not (core.id? (& root.id)))
            (!= (root-index request (& root.id)) i))
          (return
            (fail
              (t.InvalidRoot)
              "request.roots.id"
              (with-id "root id is malformed or duplicated" (& root.id)))))
        (for [j (iterator.range 0 (array-length (& binding.roots)))]
          (when
            (string.eq (& root.id) (& (array-ref binding.roots j).root-id))
            (set! bound (+ bound 1))))
        (when
          (!= bound 1)
          (return
            (fail
              (t.UnboundRoot)
              "binding.roots"
              (with-id "root must be bound exactly once" (& root.id)))))))
    (when
      (or
        (!= (array-ref counts 0) 1)
        (!= (array-ref counts 1) 1)
        (!= (array-ref counts 2) 1))
      (return
        (fail
          (t.InvalidRoot)
          "request.roots.role"
          "exactly one VC library, one UCRT library and one UM library root are required"))))
  (for [j (iterator.range 0 (array-length (& binding.roots)))]
    (let
      [row : (& b n.NativeRootBinding) (& (array-ref binding.roots j))]
      (when
        (or
          (< (root-index request (& row.root-id)) 0)
          (= (string.string-length (& row.host-path)) 0))
        (return
          (fail
            (t.UnboundRoot)
            "binding.roots"
            "binding names an undeclared root or an empty host path")))))
  (OkCheck))

(define (same-content?
  [a : (& a n.ContentIdentity)]
  [b : (& b n.ContentIdentity)]) : bool
  (when (!= a.algorithm-version b.algorithm-version) (return false))
  (for [k (iterator.range 0 32)]
    (when (!= (array-ref a.sha256 k) (array-ref b.sha256 k)) (return false)))
  true)

;; Exactly one regular observation per selected file and none for anything
;; else; disagreeing duplicates are a mutation.
(define (check-observations
  [request : (& r t.WindowsImportRequest)]
  [binding : (& b t.WindowsImportBinding)]
  [observed : (&mut o (__tl_dyn-array i64))]) : Check
  (when
    (> (array-length (& binding.observations)) (* 2 max-files))
    (return
      (fail
        (t.LimitExceeded)
        "binding.observations"
        "observations exceed the bound")))
  (for [j (iterator.range 0 (array-length (& binding.observations)))]
    (let
      [row : (& b t.WindowsFileObservation)
        (& (array-ref binding.observations j))]
      [file : i64 -1]
      (for [i (iterator.range 0 (array-length (& request.files)))]
        (when
          (and
            (string.eq (& row.root-id) (& (array-ref request.files i).root-id))
            (string.eq
              (& row.relative)
              (& (array-ref request.files i).relative)))
          (set! file i)))
      (when
        (< file 0)
        (return
          (fail
            (t.ObservationMismatch)
            "binding.observations"
            (with-id "observation matches no selected file" (& row.relative)))))
      (when
        (>= (array-ref (deref observed) file) 0)
        (let
          [first : (& b t.WindowsFileObservation)
            (&
              (array-ref binding.observations (array-ref (deref observed) file)))]
          (return
            (if (and
              (= first.size row.size)
              (= first.regular row.regular)
              (same-content? (& first.content) (& row.content)))
              (fail
                (t.DuplicateObservation)
                "binding.observations"
                (with-id "file observed more than once" (& row.relative)))
              (fail
                (t.ContentMutation)
                "binding.observations"
                (with-id "file observations disagree" (& row.relative)))))))
      (when
        (not row.regular)
        (return
          (fail
            (t.ObservationMismatch)
            "binding.observations.kind"
            (with-id "selected file is not a regular file" (& row.relative)))))
      (set! (array-ref (deref observed) file) j)))
  (for [i (iterator.range 0 (array-length (& request.files)))]
    (when
      (< (array-ref (deref observed) i) 0)
      (return
        (fail
          (t.MissingObservation)
          "binding.observations"
          (with-id
            "selected file has no observation"
            (& (array-ref request.files i).id))))))
  (OkCheck))

;; Names the slot of every role in `slots` (or -1) after checking ids, paths,
;; root roles, leaf names, duplicates and tool-family consistency.
(define (check-files
  [request : (& r t.WindowsImportRequest)]
  [slots : (&mut s (Array i64 17))]) : Check
  (let
    [llvm : bool
      (match request.family
        [(t.FamilyLlvm) true]
        [_ false])]
    (for [k (iterator.range 0 role-count)]
      (set! (array-ref (deref slots) k) -1))
    (for [i (iterator.range 0 (array-length (& request.files)))]
      (let
        [file : (& r t.WindowsImportFile) (& (array-ref request.files i))]
        [role : i64 (role-index (& file.role))]
        [root : i64 (root-index request (& file.root-id))]
        [name : String (admit.leaf (& file.relative))]
        (when
          (or
            (not (core.id? (& file.id)))
            (!= (file-index request (& file.id)) i))
          (return
            (fail
              (t.InvalidFile)
              "request.files.id"
              (with-id "file id is malformed or duplicated" (& file.id)))))
        (when
          (not (core.relative? (& file.relative)))
          (return
            (fail
              (t.PathTraversal)
              "request.files.relative"
              (with-id
                "path is not a normalized non-escaping relative path"
                (& file.id)))))
        (when
          (or
            (< root 0)
            (!=
              (root-role-index (& (array-ref request.roots root).role))
              (role-root role)))
          (return
            (fail
              (t.InvalidFile)
              "request.files.root-id"
              (with-id
                "file lives in an undeclared root or a root of the wrong role"
                (& file.id)))))
        (when
          (>= (array-ref (deref slots) role) 0)
          (return
            (fail
              (t.DuplicateRole)
              "request.files.role"
              (with-id "role is selected twice" (& file.id)))))
        (if (< role first-tool-role)
          (when
            (not
              (leaf-names?
                (& name)
                (& (array-ref library-stems role))
                ".lib"
                false))
            (for [k (iterator.range 0 first-tool-role)]
              (when
                (leaf-names?
                  (& name)
                  (& (array-ref library-stems k))
                  ".lib"
                  false)
                (return
                  (fail
                    (t.SwappedLibrary)
                    "request.files.relative"
                    (with-id
                      "file names the library of another CRT role"
                      (& file.id))))))
            (return
              (fail
                (t.InvalidFile)
                "request.files.relative"
                (with-id "file leaf does not name its role" (& file.id)))))
          (when
            (not (leaf-names? (& name) (& (tool-stem role llvm)) ".exe" true))
            (return
              (if (leaf-names?
                (& name)
                (& (tool-stem role (not llvm)))
                ".exe"
                true)
                (fail
                  (t.MixedToolFamily)
                  "request.files.relative"
                  (with-id
                    "tool belongs to the other compiler family"
                    (& file.id)))
                (fail
                  (t.InvalidFile)
                  "request.files.relative"
                  (with-id "tool leaf does not name its role" (& file.id)))))))
        (set! (array-ref (deref slots) role) i)))
    (when
      (or
        (< (array-ref (deref slots) 12) 0)
        (< (array-ref (deref slots) 14) 0)
        (< (array-ref (deref slots) 15) 0))
      (return
        (fail
          (t.MissingTool)
          "request.files.role"
          "kernel32, linker and archiver identities are required"))))
  (OkCheck))

;; Every mode declared once; a supported mode has all three CRT roles.
(define (check-modes
  [request : (& r t.WindowsImportRequest)]
  [slots : (& s (Array i64 17))]
  [supported : (&mut u (Array bool 4))]) : Check
  (let
    [seen : (Array bool 4) (make-array bool 4)]
    (for [i (iterator.range 0 (array-length (& request.modes)))]
      (let
        [row : (& r t.WindowsImportMode) (& (array-ref request.modes i))]
        [mode : i64 (mode-index (& row.mode))]
        (when
          (array-ref seen mode)
          (return
            (fail
              (t.InvalidMode)
              "request.modes"
              (with-id "CRT mode is declared twice" (& (mode-key mode))))))
        (set! (array-ref seen mode) true)
        (match row.contract
          [(t.CrtUnsupported (n.Implemented))
            (return
              (fail
                (t.InvalidMode)
                "request.modes"
                "unsupported mode cannot use the Implemented reason"))]
          [(t.CrtUnsupported _) unit]
          [(t.CrtSupported)
            (for [k (iterator.range 0 3)]
              (when
                (< (array-ref slots (+ mode (* 4 k))) 0)
                (return
                  (fail
                    (t.MissingLibrary)
                    "request.files"
                    (with-id
                      "supported CRT mode lacks a library"
                      (& (array-ref library-stems (+ mode (* 4 k)))))))))
            (set! (array-ref (deref supported) mode) true)])))
    (for [mode (iterator.range 0 4)]
      (when
        (not (array-ref seen mode))
        (return
          (fail
            (t.InvalidMode)
            "request.modes"
            (with-id "every CRT mode must be declared" (& (mode-key mode))))))))
  (OkCheck))

(define (mismatch-value [mode : i64]) : String
  (cond
    [(= mode 0) "runtimelibrary=md_dynamicrelease"]
    [(= mode 1) "runtimelibrary=mdd_dynamicdebug"]
    [(= mode 2) "runtimelibrary=mt_staticrelease"]
    [else "runtimelibrary=mtd_staticdebug"]))

;; Probe evidence must name the mode's startup library, may name its own
;; vcruntime/UCRT or OLDNAMES, and never names another mode's library.
(define (check-evidence
  [request : (& r t.WindowsImportRequest)]
  [supported : (& u (Array bool 4))]) : Check
  (let
    [seen : (Array bool 4) (make-array bool 4)]
    (for [i (iterator.range 0 (array-length (& request.evidence)))]
      (let
        [row : (& r t.WindowsDirectiveEvidence)
          (& (array-ref request.evidence i))]
        [mode : i64 (mode-index (& row.mode))]
        [startup : bool false]
        (when
          (or
            (array-ref seen mode)
            (not (array-ref supported mode))
            (> (array-length (& row.default-libs)) 8)
            (> (array-length (& row.mismatches)) 8))
          (return
            (fail
              (t.InvalidEvidence)
              "request.evidence"
              (with-id
                "evidence is duplicated, oversized or names an unsupported mode"
                (& (mode-key mode))))))
        (set! (array-ref seen mode) true)
        (for [j (iterator.range 0 (array-length (& row.default-libs)))]
          (let
            [name : String (lower (& (array-ref row.default-libs j)))]
            [owner : i64 -1]
            (for [k (iterator.range 0 12)]
              (when
                (or
                  (string.eq (& name) (& (array-ref library-stems k)))
                  (string.eq
                    (& name)
                    (&
                      (str_cat.str-cat
                        (string.copy (& (array-ref library-stems k)))
                        ".lib"))))
                (set! owner k)))
            (cond
              [(= owner mode) (set! startup true)]
              [(>= owner 0)
                (when
                  (!= (- owner (* 4 (/ owner 4))) mode)
                  (return
                    (fail
                      (t.MixedCrtDirective)
                      "request.evidence.default-libs"
                      (with-id
                        "directive names another CRT mode's library"
                        (& name)))))]
              [(or
                  (string.eq (& name) "oldnames")
                  (string.eq (& name) "oldnames.lib"))
                unit]
              [else
                (return
                  (fail
                    (t.InvalidEvidence)
                    "request.evidence.default-libs"
                    (with-id "unexpected default library" (& name))))])))
        (when
          (not startup)
          (return
            (fail
              (t.MissingDefaultLib)
              "request.evidence.default-libs"
              (with-id
                "probe object lacks the mode's startup library"
                (& (mode-key mode))))))
        (for [j (iterator.range 0 (array-length (& row.mismatches)))]
          (let
            [value : String (lower (& (array-ref row.mismatches j)))]
            (when
              (not (string.eq (& value) (& (mismatch-value mode))))
              (return
                (fail
                  (t.MixedCrtDirective)
                  "request.evidence.mismatches"
                  (with-id "mismatch row disagrees with the CRT mode" (& value))))))))))
  (OkCheck))

(define (output-of [index : i64]) : t.WindowsOutput
  (cond
    [(= index 0) (t.ConsoleExe)]
    [(= index 1) (t.ConsoleWideExe)]
    [(= index 2) (t.GuiExe)]
    [(= index 3) (t.GuiWideExe)]
    [else (t.DllOutput)]))

;: Stable key of an output (`console`, `wconsole`, `gui`, `wgui`, `dll`).
(define (output-key [index : i64]) : String
  (cond
    [(= index 0) "console"]
    [(= index 1) "wconsole"]
    [(= index 2) "gui"]
    [(= index 3) "wgui"]
    [else "dll"]))

(define (profile-mode [mode : i64] [output : i64]) : String
  (str_cat.str-cat (mode-key mode) "." (output-key output)))

;: The documented CRT entry symbol of an output.
(define (output-entry [index : i64]) : String
  (cond
    [(= index 0) "mainCRTStartup"]
    [(= index 1) "wmainCRTStartup"]
    [(= index 2) "WinMainCRTStartup"]
    [(= index 3) "wWinMainCRTStartup"]
    [else "_DllMainCRTStartup"]))

(define (native-output [index : i64]) : n.NativeOutputKind
  (if (= index 4)
    (n.PeDll)
    (n.StaticExecutable)))

(define (capability-support
  [kind : (& k n.CapabilityKind)]
  [output : i64]
  [evidence : bool]) : n.CapabilitySupport
  (match kind
    [(or (n.ObjectInputs) (n.ArchiveInputs) (n.ImportLibraryInputs)
         (n.SystemImports))
      (n.Supported (n.Implemented))]
    [(or (n.DefaultLibraries) (n.Directives))
      (if evidence
        (n.Supported (n.Implemented))
        (n.Unsupported (n.RequiresTargetConsumer)))]
    [(or (n.SharedInputs) (n.VersionMaps) (n.Ifunc) (n.Dwarf)
         (n.OutputStaticPie) (n.OutputPie) (n.OutputDynamic) (n.OutputElfDso))
      (n.Unsupported (n.TargetMismatch))]
    [(n.OutputFreestandingStatic) (n.Unsupported (n.CompilerFreestandingOnly))]
    [_
      (let
        [target : n.NativeOutputKind (native-output output)]
        (if (=
          (core.capability-index kind)
          (core.capability-index (& (core.output-capability (& target)))))
          (n.Supported (n.Implemented))
          (n.Unsupported (n.RequiresTargetConsumer))))]))

(define (profile-file
  [request : (& r t.WindowsImportRequest)]
  [binding : (& b t.WindowsImportBinding)]
  [observed : (& o (__tl_dyn-array i64))]
  [file : i64]
  [role : i64]) : n.ProfileFile
  (let
    [row : (& r t.WindowsImportFile) (& (array-ref request.files file))]
    [import-library : bool
      (or (= role 12) (and (>= role 4) (< (- role (* 4 (/ role 4))) 2)))]
    (n.ProfileFile
      (string.copy (& row.id))
      (n.NativePathRef
        (string.copy (& row.root-id))
        (string.copy (& row.relative))
        (if import-library
          (n.ImportLibraryFile)
          (n.StaticArchiveFile))
        (n.ExactContent
          (clone.deep
            (array-ref binding.observations (array-ref observed file)).content))))))

;; A stored frame must stand on its own without the import result's tool
;; inventory. Only the four tool roles reach tool-identities.
(define (profile-tools [tools : (& (__tl_dyn-array t.WindowsToolIdentity))]) : (__tl_dyn-array
    n.ProfileTool)
  (let
    [rows (__tl_make-array n.ProfileTool (array-length tools))]
    (for [i (iterator.range 0 (array-length tools))]
      (let
        [tool (& (array-ref (deref tools) i))]
        (set!
          (array-ref rows i)
          (n.ProfileTool
            (string.copy (& tool.id))
            (match tool.role
              [(t.CompilerTool) (n.DriverRole)]
              [(t.LinkerTool) (n.LinkerRole)]
              [(t.ArchiverTool) (n.ArchiverRole)]
              [_ (n.AssemblerRole)])
            (string.copy (& tool.root-id))
            (string.copy (& tool.relative))
            tool.size
            (clone.deep tool.content)))))
    rows))

(define (mode-profile
  [request : (& r t.WindowsImportRequest)]
  [binding : (& b t.WindowsImportBinding)]
  [observed : (& o (__tl_dyn-array i64))]
  [slots : (& s (Array i64 17))]
  [floor : (& f n.RuntimeVersion)]
  [tools : (& (__tl_dyn-array n.ProfileTool))]
  [mode : i64]
  [output : i64]) : n.NativeToolchainProfile
  (let
    [id : String
      (str_cat.str-cat
        (string.copy (& request.profile-id))
        "."
        (profile-mode mode output))]
    [evidence : bool false]
    [roles : (Array i64 4) (array mode (+ mode 4) (+ mode 8) 12)]
    [positions : (Array n.InputPosition 4)
      (array
        (n.StartupInput)
        (n.RuntimeInput)
        (n.RuntimeInput)
        (n.DefaultInput))]
    [outputs : (__tl_dyn-array n.NativeOutputKind)
      (__tl_make-array n.NativeOutputKind 1)]
    [seal-tools? (> (array-length tools) 0)]
    [roots : (__tl_dyn-array n.LogicalRoot)
      (__tl_make-array
        n.LogicalRoot
        (if seal-tools?
          (array-length (& request.roots))
          3))]
    [files : (__tl_dyn-array n.ProfileFile) (__tl_make-array n.ProfileFile 4)]
    [inputs : (__tl_dyn-array n.ProfileInput)
      (__tl_make-array n.ProfileInput 4)]
    [identities : (__tl_dyn-array String) (__tl_make-array String 1)]
    [capabilities : (__tl_dyn-array n.CapabilityRow)
      (__tl_make-array n.CapabilityRow 35)]
    [kinds : (Array n.CapabilityKind 35) (admit.capability-kinds)]
    [image : n.WindowsImagePolicy
      (clone.deep (profiles.freestanding-profile (n.WindowsX86_64)).windows)]
    [next : i64 0]
    (for [i (iterator.range 0 (array-length (& request.evidence)))]
      (when
        (= (mode-index (& (array-ref request.evidence i).mode)) mode)
        (set! evidence true)))
    (set! (array-ref outputs 0) (native-output output))
    (set! (array-ref identities 0) "typelisp.msvc-runtime.v1")
    (for [i (iterator.range 0 (array-length (& request.roots)))]
      (let
        [root : (& r t.WindowsImportRoot) (& (array-ref request.roots i))]
        (when
          (or seal-tools? (< (root-role-index (& root.role)) 3))
          (set!
            (array-ref roots next)
            (n.LogicalRoot (string.copy (& root.id)) (n.UnspecifiedContent)))
          (set! next (+ next 1)))))
    (for [k (iterator.range 0 4)]
      (let
        [file : i64 (array-ref slots (array-ref roles k))]
        (set!
          (array-ref files k)
          (profile-file request binding observed file (array-ref roles k)))
        (set!
          (array-ref inputs k)
          (n.ProfileInput
            (clone.deep (array-ref positions k))
            (string.copy (& (array-ref request.files file).id))
            false
            (n.ProfileRowOrigin (string.copy (& id)) "inputs" (cast k : u64))))))
    (for [k (iterator.range 0 35)]
      (let
        [kind : n.CapabilityKind (clone.deep (array-ref kinds k))]
        [value : n.CapabilitySupport
          (capability-support (& kind) output evidence)]
        [helper : String
          (match value
            [(n.Supported _) "typelisp.msvc-runtime.v1"]
            [_ ""])]
        (set!
          (array-ref capabilities k)
          (n.CapabilityRow
            kind
            value
            "typelisp.native-link.capability.v1"
            helper))))
    (set!
      image.subsystem
      (if (< output 2)
        (n.ConsoleSubsystem)
        (n.GuiSubsystem)))
    (when (= output 4) (set! image.image-base (cast 6442450944 : u64)))
    (n.NativeToolchainProfile
      n.profile-schema-version
      (cast 0 : u32)
      id
      request.profile-version
      (n.WindowsX86_64)
      "x86_64-pc-windows-msvc"
      (n.WindowsAMD64)
      (n.MsvcRuntime)
      (n.RuntimeVersion floor.major floor.minor floor.patch)
      outputs
      roots
      files
      inputs
      (clone.deep (deref tools))
      (__tl_make-array n.ProfileSearchRoot 0)
      identities
      (n.RuntimeEntry (output-entry output))
      (n.CrtStartup
        (string.copy (& (array-ref request.files (array-ref slots mode)).id)))
      image
      (n.NoInterpreter)
      (__tl_make-array n.SystemImport 0)
      (clone.deep request.debug)
      capabilities
      (clone.deep request.hardening))))

(define (declared-reason [request : (& r t.WindowsImportRequest)] [mode : i64]) : n.CapabilityReason
  (for [i (iterator.range 0 (array-length (& request.modes)))]
    (when
      (= (mode-index (& (array-ref request.modes i).mode)) mode)
      (match (array-ref request.modes i).contract
        [(t.CrtUnsupported why) (return (clone.deep why))]
        [_ unit])))
  (n.NotImplemented))

(define (tool-identities
  [request : (& r t.WindowsImportRequest)]
  [binding : (& b t.WindowsImportBinding)]
  [observed : (& o (__tl_dyn-array i64))]
  [slots : (& s (Array i64 17))]) : (__tl_dyn-array t.WindowsToolIdentity)
  (let
    [count : i64 0]
    (for [role (iterator.range first-tool-role role-count)]
      (when (>= (array-ref slots role) 0) (set! count (+ count 1))))
    (let
      [tools : (__tl_dyn-array t.WindowsToolIdentity)
        (__tl_make-array t.WindowsToolIdentity count)]
      [next : i64 0]
      (for [role (iterator.range first-tool-role role-count)]
        (let
          [i : i64 (array-ref slots role)]
          (when
            (>= i 0)
            (let
              [file : (& r t.WindowsImportFile) (& (array-ref request.files i))]
              [seen : (& b t.WindowsFileObservation)
                (& (array-ref binding.observations (array-ref observed i)))]
              (set!
                (array-ref tools next)
                (t.WindowsToolIdentity
                  (string.copy (& file.id))
                  (clone.deep file.role)
                  (string.copy (& file.root-id))
                  (string.copy (& file.relative))
                  seen.size
                  (clone.deep seen.content)))
              (set! next (+ next 1))))))
      tools)))

;: Validate `request` against `binding` and import one profile per CRT mode
;: and output, or the first stable typed failure. For storage, seal the
;: selected tools in each profile before its one canonical admission.
(define (import-request
  [request : (& r t.WindowsImportRequest)]
  [binding : (& b t.WindowsImportBinding)]
  [seal-tools? : bool]) : t.WindowsImportOutcome
  (let
    [floor : n.RuntimeVersion
      (n.RuntimeVersion (cast 0 : u32) (cast 0 : u32) (cast 0 : u32))]
    [slots : (Array i64 17) (make-array i64 17)]
    [supported : (Array bool 4) (make-array bool 4)]
    [observed : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length (& request.files)))]
    (for [i (iterator.range 0 (array-length (& request.files)))]
      (set! (array-ref observed i) -1))
    (match (check-header request (&mut floor))
      [(ErrCheck error) (return (t.ErrWindowsImport error))]
      [(OkCheck) unit])
    (match (check-roots request binding)
      [(ErrCheck error) (return (t.ErrWindowsImport error))]
      [(OkCheck) unit])
    (match (check-files request (&mut slots))
      [(ErrCheck error) (return (t.ErrWindowsImport error))]
      [(OkCheck) unit])
    (match (check-observations request binding (&mut observed))
      [(ErrCheck error) (return (t.ErrWindowsImport error))]
      [(OkCheck) unit])
    (match (check-modes request (& slots) (&mut supported))
      [(ErrCheck error) (return (t.ErrWindowsImport error))]
      [(OkCheck) unit])
    (match (check-evidence request (& supported))
      [(ErrCheck error) (return (t.ErrWindowsImport error))]
      [(OkCheck) unit])
    (let
      [tools (tool-identities request binding (& observed) (& slots))]
      [sealed
        (if seal-tools?
          (profile-tools (& tools))
          (__tl_make-array n.ProfileTool 0))]
      [outcomes : (__tl_dyn-array t.WindowsProfileOutcome)
        (__tl_make-array t.WindowsProfileOutcome (* 4 output-count))]
      (for [mode (iterator.range 0 4)]
        (for [output (iterator.range 0 output-count)]
          (set!
            (array-ref outcomes (+ (* mode output-count) output))
            (t.WindowsProfileOutcome
              (mode-of mode)
              (output-of output)
              (if (array-ref supported mode)
                (match (admit.admit
                  (mode-profile
                    request
                    binding
                    (& observed)
                    (& slots)
                    (& floor)
                    (& sealed)
                    mode
                    output)
                  (native-output output)
                  "")
                  [(admit.AdmitRejected field detail)
                    (return
                      (t.ErrWindowsImport
                        (t.WindowsImportError (t.ProfileInvalid) field detail)))]
                  [(admit.Admitted profile frame identity)
                    (t.WindowsProfile profile frame identity)])
                (t.WindowsNotSupported (declared-reason request mode)))))))
      (t.OkWindowsImport (t.WindowsImportResult outcomes tools)))))