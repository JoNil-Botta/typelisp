(import native_link_manifest_types as n)
(import native_link_manifest_profiles as profiles)
(import toolchain_profile_windows_import_types as t)
(import toolchain_profile_windows_import_core as wi)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.test)

(define (file
  [id : String]
  [role : t.WindowsFileRole]
  [root : String]
  [relative : String]) : t.WindowsImportFile
  (t.WindowsImportFile id role root relative))

(define (mode-of [index : i64]) : t.WindowsCrtMode
  (cond
    [(= index 0) (t.CrtMd)]
    [(= index 1) (t.CrtMdd)]
    [(= index 2) (t.CrtMt)]
    [else (t.CrtMtd)]))

(define stems : (Array String 12)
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
    "libucrtd"))

;; A VS 2022 x64 toolset plus Windows 11 SDK inventory, MSVC tools. With
;; `debug` false the debug CRT libraries are absent (an xwin default tree)
;; and MDd/MTd are declared unsupported.
(define (request [debug : bool]) : t.WindowsImportRequest
  (let
    [count : i64
      (if debug
        17
        9)]
    [files : (__tl_dyn-array t.WindowsImportFile)
      (__tl_make-array t.WindowsImportFile count)]
    [roots : (__tl_dyn-array t.WindowsImportRoot)
      (__tl_make-array t.WindowsImportRoot 4)]
    [modes : (__tl_dyn-array t.WindowsImportMode)
      (__tl_make-array t.WindowsImportMode 4)]
    [next : i64 0]
    (set! (array-ref roots 0) (t.WindowsImportRoot "vc" (t.VcLibRoot)))
    (set! (array-ref roots 1) (t.WindowsImportRoot "ucrt" (t.UcrtLibRoot)))
    (set! (array-ref roots 2) (t.WindowsImportRoot "um" (t.UmLibRoot)))
    (set! (array-ref roots 3) (t.WindowsImportRoot "tools" (t.ToolRoot)))
    (for [k (iterator.range 0 12)]
      (let
        [mode : i64 (- k (* 4 (/ k 4)))]
        [group : i64 (/ k 4)]
        (when
          (or debug (= mode 0) (= mode 2))
          (set!
            (array-ref files next)
            (file
              (string.copy (& (array-ref stems k)))
              (cond
                [(= group 0) (t.CrtStartupLib (mode-of mode))]
                [(= group 1) (t.VcruntimeLib (mode-of mode))]
                [else (t.UcrtLib (mode-of mode))])
              (if (= group 2)
                "ucrt"
                "vc")
              (str_cat.str-cat (string.copy (& (array-ref stems k))) ".lib")))
          (set! next (+ next 1)))))
    (set!
      (array-ref files next)
      (file "kernel32" (t.Kernel32Lib) "um" "kernel32.Lib"))
    (set!
      (array-ref files (+ next 1))
      (file "link" (t.LinkerTool) "tools" "link.exe"))
    (set!
      (array-ref files (+ next 2))
      (file "lib" (t.ArchiverTool) "tools" "lib.exe"))
    (when
      debug
      (set!
        (array-ref files (+ next 3))
        (file "cl" (t.CompilerTool) "tools" "cl.exe"))
      (set!
        (array-ref files (+ next 4))
        (file "ml64" (t.AssemblerTool) "tools" "ml64.exe")))
    (for [m (iterator.range 0 4)]
      (set!
        (array-ref modes m)
        (t.WindowsImportMode
          (mode-of m)
          (if (or debug (= m 0) (= m 2))
            (t.CrtSupported)
            (t.CrtUnsupported (n.RequiresSealedRuntime))))))
    (t.WindowsImportRequest
      t.windows-import-schema-version
      "vs2022"
      (cast 1 : u32)
      (t.FamilyMsvc)
      "14.44.35207"
      "10.0.26100.0"
      "10.0.26100.0"
      roots
      files
      modes
      (__tl_make-array t.WindowsDirectiveEvidence 0)
      (n.DebugPolicy (n.NoDebug) (n.NoBuildId) (n.NoPdb) true)
      (clone.deep (profiles.freestanding-profile (n.WindowsX86_64)).hardening))))

(define (content [seed : i64]) : n.ContentIdentity
  (let
    [digest : (Array u8 32) (make-array u8 32)]
    (for [k (iterator.range 0 32)]
      (set! (array-ref digest k) (cast (bit-and (+ seed (* k 7)) 255) : u8)))
    (n.ContentIdentity (cast 1 : u32) digest)))

(define (binding [req : (& r t.WindowsImportRequest)] [prefix : String]) : t.WindowsImportBinding
  (let
    [roots : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding 4)]
    [seen : (__tl_dyn-array t.WindowsFileObservation)
      (__tl_make-array t.WindowsFileObservation (array-length (& req.files)))]
    (for [i (iterator.range 0 4)]
      (set!
        (array-ref roots i)
        (n.NativeRootBinding
          (string.copy (& (array-ref req.roots i).id))
          (str_cat.str-cat
            (string.copy (& prefix))
            (string.copy (& (array-ref req.roots i).id))))))
    (for [i (iterator.range 0 (array-length (& req.files)))]
      (set!
        (array-ref seen i)
        (t.WindowsFileObservation
          (string.copy (& (array-ref req.files i).root-id))
          (string.copy (& (array-ref req.files i).relative))
          true
          (cast (+ 100 i) : u64)
          (content i))))
    (t.WindowsImportBinding roots seen)))

(define (outcome [req : (& r t.WindowsImportRequest)]) : t.WindowsImportOutcome
  (let
    [bound : t.WindowsImportBinding (binding req "C:/sdk/")]
    (wi.import-request req (& bound) false)))

(define (reason-of [result : (& r t.WindowsImportOutcome)]) : String
  (match result
    [(t.OkWindowsImport _) "ok"]
    [(t.ErrWindowsImport error)
      (str_cat.str-cat
        (string.copy (& error.field))
        ": "
        (string.copy (& error.detail)))]))

(define (expect-reason
  [req : (& r t.WindowsImportRequest)]
  [reason : t.WindowsImportReason]
  [label : String]) : unit
  (let
    [result : t.WindowsImportOutcome (outcome req)]
    (test.assert-true
      (match (& result)
        [(t.ErrWindowsImport error)
          (t.eq-windows-import-reason (& error.reason) (& reason))]
        [_ false])
      (str_cat.str-cat label " -> " (reason-of (& result))))))

(define (frame-of [result : (& r t.WindowsImportOutcome)] [index : i64]) : (__tl_dyn-array
    u8)
  (match result
    [(t.OkWindowsImport value)
      (match (array-ref value.profiles index).status
        [(t.WindowsProfile _ frame _) (clone.deep frame)]
        [_ (__tl_make-array u8 0)])]
    [_ (__tl_make-array u8 0)]))

(define (same-bytes?
  [a : (& a (__tl_dyn-array u8))]
  [b : (& b (__tl_dyn-array u8))]) : bool
  (when (!= (array-length a) (array-length b)) (return false))
  (for [i (iterator.range 0 (array-length a))]
    (when (!= (array-ref a i) (array-ref b i)) (return false)))
  true)

(test
  windows-import-full-vs2022-sdk11-inventory
  (let
    [req : t.WindowsImportRequest (request true)]
    [result : t.WindowsImportOutcome (outcome (& req))]
    (match (& result)
      [(t.ErrWindowsImport _) (test.assert-true false (reason-of (& result)))]
      [(t.OkWindowsImport value)
        (test.assert-true
          (= (array-length (& value.profiles)) 20)
          "4 modes x 5 outputs")
        (test.assert-true
          (= (array-length (& value.tools)) 4)
          "four tool identities")
        (for [i (iterator.range 0 20)]
          (match (array-ref value.profiles i).status
            [(t.WindowsProfile profile _ _)
              (test.assert-true
                (= (array-length (& profile.inputs)) 4)
                "three CRT roles plus kernel32")
              (when
                (= i 6)
                (test.assert-true
                  (string.eq (& profile.id) "vs2022.mdd.wconsole")
                  "profile id")
                (test.assert-true
                  (string.eq (& (array-ref profile.inputs 0).file-id) "msvcrtd")
                  "startup role first")
                (test.assert-true
                  (string.eq
                    (& (array-ref profile.inputs 1).file-id)
                    "vcruntimed")
                  "vcruntime role")
                (test.assert-true
                  (string.eq (& (array-ref profile.inputs 2).file-id) "ucrtd")
                  "UCRT role")
                (test.assert-true
                  (match profile.entry
                    [(n.RuntimeEntry name)
                      (string.eq (& name) "wmainCRTStartup")]
                    [_ false])
                  "wide console entry"))
              (when
                (= i 14)
                (test.assert-true
                  (match profile.entry
                    [(n.RuntimeEntry name)
                      (string.eq (& name) "_DllMainCRTStartup")]
                    [_ false])
                  "DLL entry")
                (test.assert-true
                  (match (array-ref profile.files 1).path.kind
                    [(n.StaticArchiveFile) true]
                    [_ false])
                  "MT vcruntime is static"))]
            [_ (test.assert-true false "every declared mode is supported")]))])))

(test
  windows-stored-profile-seals-selected-tools
  (let
    [req (request true)]
    [bound (binding (& req) "C:/sdk/")]
    [before (wi.import-request (& req) (& bound) true)]
    [plain (wi.import-request (& req) (& bound) false)]
    (match (& before)
      [(t.OkWindowsImport result)
        (match (& (array-ref result.profiles 0).status)
          [(t.WindowsProfile profile _ _)
            (test.assert-true
              (and
                (= (array-length (& profile.roots)) 4)
                (= (array-length (& profile.tools)) 4)
                (match (array-ref profile.tools 0).role
                  [(n.DriverRole) true]
                  [_ false])
                (match (array-ref profile.tools 1).role
                  [(n.LinkerRole) true]
                  [_ false])
                (match (array-ref profile.tools 2).role
                  [(n.ArchiverRole) true]
                  [_ false])
                (match (array-ref profile.tools 3).role
                  [(n.AssemblerRole) true]
                  [_ false]))
              "selected tools keep their roles and share one logical tool root")]
          [_ (test.assert-true false "missing profile")])]
      [_ (test.assert-true false (reason-of (& before)))])
    ;; Same linker name, root and length, different bytes.
    (set! (array-ref bound.observations 13).content (content 100))
    (let
      [after (wi.import-request (& req) (& bound) true)]
      [plain-after (wi.import-request (& req) (& bound) false)]
      (test.assert-true
        (not
          (same-bytes? (& (frame-of (& before) 0)) (& (frame-of (& after) 0))))
        "the stored profile changes with its linker")
      (test.assert-true
        (same-bytes?
          (& (frame-of (& plain) 0))
          (& (frame-of (& plain-after) 0)))
        "non-store imports keep separate tool identities"))))

(test
  windows-import-bytes-are-root-spelling-independent
  (let
    [req : t.WindowsImportRequest (request true)]
    [c-drive : t.WindowsImportBinding (binding (& req) "C:/Program Files/")]
    [d-drive : t.WindowsImportBinding (binding (& req) "D:/xwin/")]
    [a : t.WindowsImportOutcome (wi.import-request (& req) (& c-drive) false)]
    [b : t.WindowsImportOutcome (wi.import-request (& req) (& d-drive) false)]
    (test.assert-true
      (same-bytes? (& (frame-of (& a) 0)) (& (frame-of (& b) 0)))
      "drive spelling is operational only")
    (test.assert-true
      (not (same-bytes? (& (frame-of (& a) 0)) (& (frame-of (& a) 2))))
      "console and GUI profiles differ")
    (set! (array-ref d-drive.observations 0).content (content 99))
    (let
      [c : t.WindowsImportOutcome (wi.import-request (& req) (& d-drive) false)]
      (test.assert-true
        (not (same-bytes? (& (frame-of (& a) 0)) (& (frame-of (& c) 0))))
        "changed library bytes change the profile"))))

(test
  windows-import-xwin-release-only-tree
  (let
    [req : t.WindowsImportRequest (request false)]
    [result : t.WindowsImportOutcome (outcome (& req))]
    (match (& result)
      [(t.ErrWindowsImport _) (test.assert-true false (reason-of (& result)))]
      [(t.OkWindowsImport value)
        (test.assert-true
          (match (array-ref value.profiles 5).status
            [(t.WindowsNotSupported (n.RequiresSealedRuntime)) true]
            [_ false])
          "MDd keeps its declared reason")
        (test.assert-true
          (match (array-ref value.profiles 10).status
            [(t.WindowsProfile _ _ _) true]
            [_ false])
          "MT console is supported")])))

(test
  windows-import-rejects-inventory-errors
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! req.schema-version (cast 2 : u32))
    (expect-reason (& req) (t.UnknownSchemaVersion) "schema"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! req.toolset-version "14.044.35207")
    (expect-reason (& req) (t.InvalidVersion) "leading zero"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! req.ucrt-version "10.0.22621.0")
    (expect-reason (& req) (t.VersionConflict) "UCRT from another SDK"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! req.sdk-version "8.1.0.0")
    (set! req.ucrt-version "8.1.0.0")
    (expect-reason (& req) (t.VersionConflict) "pre-UCRT SDK"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! (array-ref req.files 0).relative "../msvcrt.lib")
    (expect-reason (& req) (t.PathTraversal) "traversal"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! (array-ref req.files 0).relative "libcmt.lib")
    (expect-reason (& req) (t.SwappedLibrary) "swapped startup library"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! (array-ref req.files 1).role (t.CrtStartupLib (t.CrtMd)))
    (expect-reason (& req) (t.DuplicateRole) "duplicate role"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! (array-ref req.files 9).root-id "vc")
    (expect-reason (& req) (t.InvalidFile) "UCRT in the VC root"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! req.family (t.FamilyLlvm))
    (expect-reason (& req) (t.MixedToolFamily) "MSVC tools in an LLVM import"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! (array-ref req.files 15).relative "cl2.exe")
    (expect-reason (& req) (t.InvalidFile) "unknown tool leaf")))

(test
  windows-import-rejects-mode-and-observation-errors
  (let
    [req : t.WindowsImportRequest (request false)]
    (set! (array-ref req.modes 1).contract (t.CrtSupported))
    (expect-reason (& req) (t.MissingLibrary) "MDd without debug libraries"))
  (let
    [req : t.WindowsImportRequest (request true)]
    (set! (array-ref req.modes 3).mode (t.CrtMd))
    (expect-reason (& req) (t.InvalidMode) "mode declared twice"))
  (let
    [req : t.WindowsImportRequest (request true)]
    [bound : t.WindowsImportBinding (binding (& req) "C:/")]
    (set! (array-ref bound.observations 3).relative "other.lib")
    (test.assert-true
      (match (wi.import-request (& req) (& bound) false)
        [(t.ErrWindowsImport error)
          (t.eq-windows-import-reason
            (& error.reason)
            (& (t.ObservationMismatch)))]
        [_ false])
      "stray observation"))
  (let
    [req : t.WindowsImportRequest (request true)]
    [bound : t.WindowsImportBinding (binding (& req) "C:/")]
    (set!
      (array-ref bound.observations 3).relative
      (string.copy (& (array-ref req.files 2).relative)))
    (set! (array-ref bound.observations 3).content (content 77))
    (test.assert-true
      (match (wi.import-request (& req) (& bound) false)
        [(t.ErrWindowsImport error)
          (t.eq-windows-import-reason (& error.reason) (& (t.ContentMutation)))]
        [_ false])
      "disagreeing observations"))
  (let
    [req : t.WindowsImportRequest (request true)]
    [bound : t.WindowsImportBinding (binding (& req) "C:/")]
    (set! (array-ref bound.observations 0).regular false)
    (test.assert-true
      (match (wi.import-request (& req) (& bound) false)
        [(t.ErrWindowsImport error)
          (t.eq-windows-import-reason
            (& error.reason)
            (& (t.ObservationMismatch)))]
        [_ false])
      "reparse point or directory"))
  (let
    [req : t.WindowsImportRequest (request true)]
    [bound : t.WindowsImportBinding (binding (& req) "C:/")]
    (set! (array-ref bound.roots 3).root-id "vc")
    (test.assert-true
      (match (wi.import-request (& req) (& bound) false)
        [(t.ErrWindowsImport error)
          (t.eq-windows-import-reason (& error.reason) (& (t.UnboundRoot)))]
        [_ false])
      "root bound twice")))

(define (with-evidence
  [mode : t.WindowsCrtMode]
  [libs : (Array String 2)]
  [mismatch : String]) : t.WindowsImportRequest
  (let
    [req : t.WindowsImportRequest (request true)]
    [rows : (__tl_dyn-array t.WindowsDirectiveEvidence)
      (__tl_make-array t.WindowsDirectiveEvidence 1)]
    [defaults : (__tl_dyn-array String) (__tl_make-array String 2)]
    [mismatches : (__tl_dyn-array String)
      (__tl_make-array
        String
        (if (= (string.string-length (& mismatch)) 0)
          0
          1))]
    (set! (array-ref defaults 0) (string.copy (& (array-ref libs 0))))
    (set! (array-ref defaults 1) (string.copy (& (array-ref libs 1))))
    (when
      (> (array-length (& mismatches)) 0)
      (set! (array-ref mismatches 0) mismatch))
    (set!
      (array-ref rows 0)
      (t.WindowsDirectiveEvidence mode defaults mismatches))
    (set! req.evidence rows)
    req))

(test
  windows-import-checks-crt-directive-evidence
  (let
    [req : t.WindowsImportRequest
      (with-evidence
        (t.CrtMt)
        (array "LIBCMT" "OLDNAMES")
        "RuntimeLibrary=MT_StaticRelease")]
    [result : t.WindowsImportOutcome (outcome (& req))]
    (test.assert-true
      (match (& result)
        [(t.OkWindowsImport value)
          (match (array-ref value.profiles 10).status
            [(t.WindowsProfile profile _ _)
              (match (array-ref profile.capabilities 8).support
                [(n.Supported _) true]
                [_ false])]
            [_ false])]
        [_ false])
      (str_cat.str-cat
        "MT evidence admits default libraries: "
        (reason-of (& result)))))
  (expect-reason
    (& (with-evidence (t.CrtMd) (array "MSVCRT" "LIBCMT") ""))
    (t.MixedCrtDirective)
    "MD object naming LIBCMT")
  (expect-reason
    (& (with-evidence (t.CrtMd) (array "OLDNAMES" "OLDNAMES") ""))
    (t.MissingDefaultLib)
    "MD object without MSVCRT")
  (expect-reason
    (& (with-evidence (t.CrtMd) (array "MSVCRT" "evil.lib") ""))
    (t.InvalidEvidence)
    "unexpected default library")
  (expect-reason
    (&
      (with-evidence
        (t.CrtMd)
        (array "MSVCRT" "OLDNAMES")
        "RuntimeLibrary=MT_StaticRelease"))
    (t.MixedCrtDirective)
    "mismatch row of another mode"))