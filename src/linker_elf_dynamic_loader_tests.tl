;; Loader metadata (#8298) for PIE, dynamic ET_EXEC and DSO outputs: PT_INTERP,
;; PT_DYNAMIC, DT_SONAME, DT_RUNPATH under the profile's $ORIGIN policy,
;; DT_FLAGS/DT_FLAGS_1 and DT_DEBUG, and no loader for TypeLisp-only images.
(import linker_elf_dynamic_loader as loader)
(import linker_elf_dynamic_bind as bind)
(import linker_elf_dynamic as dynamic)
(import native_link_manifest_types as native)
(import native_link_manifest_profiles as profiles)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(import stdlib.str_cat_runtime as cat)

(define (path-ref [root : (& str)] [relative : (& str)]) : native.NativePathRef
  (native.NativePathRef
    (string.copy root)
    (string.copy relative)
    (native.SharedObjectFile)
    (native.UnspecifiedContent)))

(define (control [ordinal : i64] [value : native.NativeControl]) : native.NativeLinkEvent
  (native.NativeLinkEvent
    (cast ordinal : u64)
    (cat.str-cat "test." (string.int->string ordinal))
    (native.CommandLineOrigin (cast ordinal : u64))
    (native.Control value)))

(define (shared-input [ordinal : i64]) : native.NativeLinkEvent
  (native.NativeLinkEvent
    (cast ordinal : u64)
    (cat.str-cat "test." (string.int->string ordinal))
    (native.CommandLineOrigin (cast ordinal : u64))
    (native.FileInput (path-ref "inputs" "libc.so.6"))))

;; A glibc-style profile: interpreter under `sysroot`, a `$ORIGIN` root that
;; allows `lib` and `plugins/x`, and the given RELRO requirement.
(define (glibc-profile [relro : bool]) : native.NativeToolchainProfile
  (let
    [profile : native.NativeToolchainProfile
      (profiles.freestanding-profile (native.LinuxX86_64))]
    [roots : (__tl_dyn-array native.LogicalRoot)
      (__tl_make-array native.LogicalRoot 2)]
    [files : (__tl_dyn-array native.ProfileFile)
      (__tl_make-array native.ProfileFile 2)]
    [hardening : (__tl_dyn-array native.HardeningRow)
      (__tl_make-array native.HardeningRow 1)]
    (set!
      (array-ref roots 0)
      (native.LogicalRoot "sysroot" (native.UnspecifiedContent)))
    (set!
      (array-ref roots 1)
      (native.LogicalRoot "origin" (native.UnspecifiedContent)))
    (set!
      (array-ref files 0)
      (native.ProfileFile "rp.lib" (path-ref "origin" "lib")))
    (set!
      (array-ref files 1)
      (native.ProfileFile "rp.plugins" (path-ref "origin" "plugins/x")))
    (set!
      (array-ref hardening 0)
      (native.HardeningRow
        (native.Relro)
        (if relro
          (native.Required)
          (native.Off))
        "typelisp.native-link.hardening.v1"
        ""))
    (set! profile.runtime (native.GlibcRuntime))
    (set!
      profile.interpreter
      (native.ExplicitInterpreter
        (path-ref "sysroot" "lib64/ld-linux-x86-64.so.2")))
    (set! profile.roots roots)
    (set! profile.files files)
    (set! profile.hardening hardening)
    profile))

(define (semantic
  [profile : native.NativeToolchainProfile]
  [output : native.NativeOutputKind]
  [events : (__tl_dyn-array native.NativeLinkEvent)]) : native.NativeLinkSemanticInput
  (native.NativeLinkSemanticInput
    (native.NativeLinkManifest
      (cast 1 : u32)
      (cast 0 : u32)
      (native.LinuxX86_64)
      "x86_64-unknown-linux-gnu"
      (native.SysVAMD64)
      output
      "test.loader"
      (native.ProfileIdentity
        "test.glibc"
        (cast 1 : u32)
        (native.ContentIdentity (cast 1 : u32) (make-array u8 32)))
      (native.HermeticInputs)
      (__tl_make-array native.LogicalRoot 0)
      events)
    profile))

(define (events-1 [a : native.NativeLinkEvent]) : (__tl_dyn-array
    native.NativeLinkEvent)
  (let
    [out
      : (__tl_dyn-array native.NativeLinkEvent)
      ;; lint-allow: prefer-dynamic-array-literal
      (__tl_make-array native.NativeLinkEvent 2)]
    (set! (array-ref out 0) (shared-input 0))
    (set! (array-ref out 1) a)
    out))

(define (runpath-events [root : (& str)] [relative : (& str)]) : (__tl_dyn-array
    native.NativeLinkEvent)
  (events-1 (control 1 (native.RunpathControl (path-ref root relative)))))

(define (segment-kinds [p : (& l loader.LoaderPlan)]) : String
  (let
    [out : String ""]
    (for [i (iterator.range 0 (array-length p.segments))]
      (let
        [kind : i64 (loader.segment-type (array-ref p.segments i))]
        (set!
          out
          (cat.str-cat
            out
            (cond
              [(= kind loader.pt-phdr) "P"]
              [(= kind loader.pt-interp) "I"]
              [(= kind loader.pt-load) "L"]
              [(= kind loader.pt-dynamic) "D"]
              [(= kind loader.pt-gnu-stack) "S"]
              [(= kind loader.pt-gnu-relro) "R"]
              [else "?"])))))
    out))

(define (assert-rejected
  [result : loader.LoaderResult]
  [needle : (& str)]
  [label : String]) : unit
  (match result
    [(Ok _) (test.assert-owned-string-eq "accepted" (string.copy needle) label)]
    [(Err why)
      (unless
        (string.contains (& why) needle)
        (test.assert-owned-string-eq why (string.copy needle) label))]))

(define (table-bytes [p : (& l loader.LoaderPlan)]) : (__tl_dyn-array u8)
  (let
    [check : dynamic.DynamicCheck
      (dynamic.new-check (& (dynamic.default-limits)))]
    [table : loader.LoaderTable (loader.loader-table p (&mut check))]
    (test.assert-true check.ok "loader table encodes")
    (dynamic.encode-dynamic (& table.entries) (&mut check))))

(test
  loader-pie-metadata
  (let
    [input : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.PieExecutable)
        (runpath-events "origin" "lib"))]
    (match (loader.plan (& input))
      [(Ok p)
        (test.assert-true p.dynamic "dynamic")
        (test.assert-string-eq
          (& p.interpreter)
          "/lib64/ld-linux-x86-64.so.2"
          "interpreter")
        (test.assert-string-eq (& p.runpath) "$ORIGIN/lib" "runpath")
        (test.assert-string-eq (& p.soname) "" "no soname")
        (test.assert-true p.debug "DT_DEBUG")
        (test.assert-i64-eq (cast p.flags : i64) 8 "DF_BIND_NOW")
        (test.assert-i64-eq
          (cast p.flags-1 : i64)
          134217729
          "DF_1_NOW | DF_1_PIE")
        (test.assert-owned-string-eq
          (segment-kinds (& p))
          "PILLLLDSR"
          "segments")
        (let
          [check : dynamic.DynamicCheck
            (dynamic.new-check (& (dynamic.default-limits)))]
          [table : loader.LoaderTable (loader.loader-table (& p) (&mut check))]
          (test.assert-true check.ok "table")
          (test.assert-i64-eq
            (array-length table.entries)
            4
            "RUNPATH DEBUG FLAGS FLAGS_1")
          (test.assert-i64-eq
            (array-ref table.entries 0).tag
            dynamic.dt-runpath
            "runpath tag"))]
      [(Err why) (test.assert-owned-string-eq why "" "PIE plan")])))

(test
  loader-dso-and-exec-metadata
  (let
    [dso : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.ElfSharedObject)
        (events-1 (control 1 (native.SonameControl "libtl_demo.so.1"))))]
    [exec : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile false)
        (native.PieExecutable)
        (events-1 (control 1 (native.ExportsControl (native.ExplicitExports)))))]
    (match (loader.plan (& dso))
      [(Ok p)
        (test.assert-string-eq (& p.interpreter) "" "no PT_INTERP")
        (test.assert-string-eq (& p.soname) "libtl_demo.so.1" "soname")
        (test.assert-false p.debug "no DT_DEBUG")
        (test.assert-i64-eq (cast p.flags-1 : i64) 1 "DF_1_NOW without PIE")
        (test.assert-owned-string-eq (segment-kinds (& p)) "LLLLDSR" "segments")]
      [(Err why) (test.assert-owned-string-eq why "" "DSO plan")])
    (match (loader.plan-output (& exec) (& (bind.DynamicExec)))
      [(Ok p)
        (test.assert-string-eq
          (& p.interpreter)
          "/lib64/ld-linux-x86-64.so.2"
          "interpreter")
        (test.assert-true p.debug "DT_DEBUG")
        (test.assert-i64-eq (cast p.flags : i64) 0 "lazy binding")
        (test.assert-i64-eq (cast p.flags-1 : i64) 0 "no DF_1_PIE")
        (test.assert-owned-string-eq
          (segment-kinds (& p))
          "PILLLLDS"
          "no RELRO")]
      [(Err why) (test.assert-owned-string-eq why "" "exec plan")])))

(test
  loader-runpath-origin-policy
  (let
    [ok : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.PieExecutable)
        (runpath-events "origin" "plugins/x"))]
    (match (loader.plan (& ok))
      [(Ok p)
        (test.assert-string-eq
          (& p.runpath)
          "$ORIGIN/plugins/x"
          "allowed subpath")]
      [(Err why) (test.assert-owned-string-eq why "" "allowed subpath")]))
  (let
    [case : (-> (& str) (& str) loader.LoaderResult)
      (lambda ([root : (& str)] [relative : (& str)]) : loader.LoaderResult
        (let
          [input : native.NativeLinkSemanticInput
            (semantic
              (glibc-profile true)
              (native.PieExecutable)
              (runpath-events root relative))]
          (loader.plan (& input))))]
    (assert-rejected
      (case "sysroot" "usr/lib")
      "outside the profile's $ORIGIN policy"
      "absolute")
    (assert-rejected (case "origin" "") "empty path" "empty entry")
    (assert-rejected
      (case "origin" "lib//x")
      "empty path component"
      "empty component")
    (assert-rejected (case "origin" "../lib") "escapes" "dot-dot escape")
    (assert-rejected (case "origin" "lib:/tmp") "`:` inside a path" "separator")
    (assert-rejected
      (case "origin" "other")
      "not allowed by the profile"
      "not allowed"))
  (let
    [profile : native.NativeToolchainProfile (glibc-profile true)]
    (set! profile.roots (__tl_make-array native.LogicalRoot 0))
    (let
      [input : native.NativeLinkSemanticInput
        (semantic
          profile
          (native.PieExecutable)
          (runpath-events "origin" "lib"))]
      (assert-rejected
        (loader.plan (& input))
        "declares no $ORIGIN root"
        "no origin root")))
  (let
    [input : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.PieExecutable)
        (events-1 (control 1 (native.RpathControl (path-ref "origin" "lib")))))]
    (assert-rejected (loader.plan (& input)) "DT_RPATH" "rpath")))

;; A TypeLisp-only manifest gets no loader; dynamic outputs need a native
;; requirement and an explicit interpreter.
(test
  loader-entry-gate-and-interpreter
  (let
    [freestanding : native.NativeToolchainProfile
      (profiles.freestanding-profile (native.LinuxX86_64))]
    [static : native.NativeLinkSemanticInput
      (semantic
        (profiles.freestanding-profile (native.LinuxX86_64))
        (native.FreestandingStaticExecutable)
        (__tl_make-array native.NativeLinkEvent 0))]
    [typelisp-pie : native.NativeLinkSemanticInput
      (semantic
        freestanding
        (native.PieExecutable)
        (__tl_make-array native.NativeLinkEvent 0))]
    (match (loader.plan (& static))
      [(Ok p)
        (test.assert-false p.dynamic "no .dynamic")
        (test.assert-string-eq (& p.interpreter) "" "no PT_INTERP")
        (test.assert-i64-eq (array-length p.segments) 0 "no dynamic segments")]
      [(Err why) (test.assert-owned-string-eq why "" "static plan")])
    (assert-rejected
      (loader.plan (& typelisp-pie))
      "C/native requirement"
      "TypeLisp-only PIE"))
  (let
    [profile : native.NativeToolchainProfile (glibc-profile true)]
    (set! profile.interpreter (native.NoInterpreter))
    (let
      [input : native.NativeLinkSemanticInput
        (semantic
          profile
          (native.PieExecutable)
          (events-1
            (control 1 (native.ExportsControl (native.ExplicitExports)))))]
      (assert-rejected
        (loader.plan (& input))
        "explicit interpreter"
        "no interpreter")))
  (let
    [input : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.ElfSharedObject)
        (events-1
          (control 1 (native.InterpreterControl (native.ProfileInterpreter)))))]
    (assert-rejected
      (loader.plan (& input))
      "cannot request an interpreter"
      "DSO interpreter"))
  (let
    [input : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.FreestandingStaticExecutable)
        (events-1
          (control 1 (native.InterpreterControl (native.ProfileInterpreter)))))]
    (assert-rejected
      (loader.plan (& input))
      "static image"
      "static interpreter"))
  (let
    [profile : native.NativeToolchainProfile (glibc-profile true)]
    (set!
      profile.interpreter
      (native.ExplicitInterpreter (path-ref "sysroot" "lib64/../ld.so")))
    (let
      [input : native.NativeLinkSemanticInput
        (semantic
          profile
          (native.PieExecutable)
          (__tl_make-array native.NativeLinkEvent 0))]
      (assert-rejected (loader.plan (& input)) "escapes" "interpreter escape"))))

(test
  loader-deterministic-and-segment-checks
  (let
    [a : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.PieExecutable)
        (runpath-events "origin" "lib"))]
    [b : native.NativeLinkSemanticInput
      (semantic
        (glibc-profile true)
        (native.PieExecutable)
        (runpath-events "origin" "lib"))]
    (match (loader.plan (& a))
      [(Ok first)
        (match (loader.plan (& b))
          [(Ok second)
            (let
              [x : (__tl_dyn-array u8) (table-bytes (& first))]
              [y : (__tl_dyn-array u8) (table-bytes (& second))]
              (test.assert-i64-eq (array-length x) (array-length y) "same size")
              (for [i (iterator.range 0 (array-length x))]
                (test.assert-i64-eq
                  (cast (array-ref x i) : i64)
                  (cast (array-ref y i) : i64)
                  "identical .dynamic bytes")))]
          [(Err why) (test.assert-owned-string-eq why "" "second plan")])
        ;; PT_INTERP after a PT_LOAD and a missing PT_DYNAMIC are rejected.
        (let
          [swapped : i64 (array-ref first.segments 1)]
          (set! (array-ref first.segments 1) (array-ref first.segments 2))
          (set! (array-ref first.segments 2) swapped)
          (assert-rejected
            (loader.check-segments (& first))
            "PT_INTERP follows a PT_LOAD"
            "order")
          (set! (array-ref first.segments 2) (array-ref first.segments 1))
          (set! (array-ref first.segments 6) (array-ref first.segments 1))
          (assert-rejected
            (loader.check-segments (& first))
            "without PT_DYNAMIC"
            "no dynamic"))]
      [(Err why) (test.assert-owned-string-eq why "" "first plan")])))