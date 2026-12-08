;; Loader-facing metadata of a dynamic ELF image (#8298): PT_INTERP and its
;; path, PT_DYNAMIC, DT_SONAME, DT_RUNPATH under an explicit $ORIGIN policy,
;; DT_FLAGS/DT_FLAGS_1 and DT_DEBUG. Every value comes from the typed manifest
;; and toolchain profile; nothing falls back to a host default. A manifest
;; with no C/native requirement gets no loader at all: no PT_INTERP, no
;; .dynamic and so no DT_NEEDED.
(import native_link_manifest_types as native)
(import linker_elf_dynamic as dynamic)
(import linker_elf_dynamic_bind as bind)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

;; Program header types and flags.
(define pt-load : i64
  1)
(define pt-dynamic : i64
  2)
(define pt-interp : i64
  3)
(define pt-phdr : i64
  6)
(define pt-gnu-stack : i64
  1685382481)
(define pt-gnu-relro : i64
  1685382482)
(define pf-x : i64
  1)
(define pf-w : i64
  2)
(define pf-r : i64
  4)

(defstruct LoaderPlan
  ;; False for a static image: every other field is then empty.
  (dynamic bool)
  (output bind.Output)
  ;; The PT_INTERP path without its NUL, or "".
  (interpreter String)
  (soname String)
  ;; The DT_RUNPATH value, entries joined by `:`, or "".
  (runpath String)
  (flags u64)
  (flags-1 u64)
  (debug bool)
  (relro bool)
  ;; Program headers in file order, each `(p_type << 3) | p_flags`.
  (segments (__tl_dyn-array i64)))

(defenum LoaderResult
  (Ok LoaderPlan)
  (Err String))

(define (segment-type [segment : i64]) : i64
  (shr segment 3))

(define (segment-flags [segment : i64]) : i64
  (bit-and segment 7))

(define (static-plan) : LoaderPlan
  (LoaderPlan
    false
    (bind.Pie)
    ""
    ""
    ""
    (cast 0 : u64)
    (cast 0 : u64)
    false
    false
    (__tl_make-array i64 0)))

(define (fail [why : (& str)]) : LoaderResult
  (Err (cat.str-cat "loader metadata: " (string.copy why))))

;; A logical path's problem as a loader path, or "": no empty component (an
;; empty runpath entry means the current directory), no `.` or `..`, and no
;; `:` that would split a runpath entry.
(define (path-problem [path : (& str)]) : String
  (let
    [n : i64 (string.string-length path)]
    [start : i64 0]
    (when (= n 0) (return "empty path"))
    (for [i (iterator.range 0 (+ n 1))]
      (when
        (or (= i n) (= (string.string-ref path i) '/'))
        (let
          [size : i64 (- i start)]
          (cond
            [(= size 0) (return "empty path component")]
            [(and (= size 1) (= (string.string-ref path start) '.'))
              (return "`.` path component")]
            [(and
                (= size 2)
                (= (string.string-ref path start) '.')
                (= (string.string-ref path (+ start 1)) '.'))
              (return "`..` escapes the path's root")]
            [else unit]))
        (set! start (+ i 1)))
      (when
        (and (< i n) (= (string.string-ref path i) ':'))
        (return "`:` inside a path")))
    ""))

(define (shared-object-file? [path : (& native.NativePathRef)]) : bool
  (match path.kind
    [(native.SharedObjectFile) true]
    [_ false]))

;; #7042's entry gate: a shared input, a library lookup or a C runtime.
(define (native-requirement? [semantic : (& s native.NativeLinkSemanticInput)]) : bool
  (when
    (match semantic.profile.runtime
      [(or (native.GlibcRuntime) (native.MuslRuntime)) true]
      [_ false])
    (return true))
  (for [event (& semantic.manifest.events)]
    (when
      (match (& event.payload)
        [(native.FileInput path) (shared-object-file? path)]
        [(native.ProfileFileInput _ path) (shared-object-file? path)]
        [(native.LibraryLookup _) true]
        [_ false])
      (return true)))
  false)

(defenum OutputResult
  (Dynamic bind.Output)
  (Static)
  (Err String))

;; The manifest has no dynamic ET_EXEC kind; that output reaches `plan` only
;; through a binding policy.
(define (output-kind [manifest : (& s native.NativeLinkManifest)]) : OutputResult
  (match manifest.output
    [(native.PieExecutable) (Dynamic (bind.Pie))]
    [(native.ElfSharedObject) (Dynamic (bind.Dso))]
    [(or (native.FreestandingStaticExecutable) (native.StaticExecutable))
      (Static)]
    [_ (Err "loader metadata: output kind has no ELF loader plan")]))

(define (interpreter-path [policy : (& native.InterpreterPolicy)]) : LoaderResult
  (match policy
    [(native.ExplicitInterpreter path)
      (let
        [problem : String (path-problem (& path.relative))]
        (if (> (string.string-length (& problem)) 0)
          (fail
            (&
              (cat.str-cat
                "interpreter "
                (string.copy (& path.relative))
                ": "
                problem)))
          (let
            [plan : LoaderPlan (static-plan)]
            (set!
              plan.interpreter
              (cat.str-cat "/" (string.copy (& path.relative))))
            (Ok plan))))]
    [_
      (fail "a dynamic executable requires the profile's explicit interpreter")]))

;; $ORIGIN policy: the profile declares a logical root `origin`, and each
;; allowed subpath as a profile file under it. Any other root, which would be
;; an absolute path, an empty entry and a `..` escape are rejected.
(define (runpath-entry
  [profile : (& s native.NativeToolchainProfile)]
  [path : (& native.NativePathRef)]) : LoaderResult
  (let
    [label : String
      (cat.str-cat
        (string.copy (& path.root-id))
        "/"
        (string.copy (& path.relative)))]
    [declared : bool false]
    [allowed : bool false]
    (unless
      (string.eq (& path.root-id) "origin")
      (return
        (fail
          (&
            (cat.str-cat
              "runpath "
              label
              ": outside the profile's $ORIGIN policy")))))
    (for [root (& profile.roots)]
      (when (string.eq (& root.id) "origin") (set! declared true)))
    (unless
      declared
      (return
        (fail
          (&
            (cat.str-cat
              "runpath "
              label
              ": the profile declares no $ORIGIN root")))))
    (let
      [problem : String (path-problem (& path.relative))]
      (when
        (> (string.string-length (& problem)) 0)
        (return (fail (& (cat.str-cat "runpath " label ": " problem))))))
    (for [file (& profile.files)]
      (when
        (and
          (string.eq (& file.path.root-id) "origin")
          (string.eq (& file.path.relative) (& path.relative)))
        (set! allowed true)))
    (unless
      allowed
      (return
        (fail (& (cat.str-cat "runpath " label ": not allowed by the profile")))))
    (let
      [plan : LoaderPlan (static-plan)]
      (set!
        plan.runpath
        (cat.str-cat "$ORIGIN/" (string.copy (& path.relative))))
      (Ok plan))))

(define (relro? [semantic : (& s native.NativeLinkSemanticInput)]) : bool
  (let
    [required : bool false]
    (for [row (& semantic.profile.hardening)]
      (when
        (match row.feature
          [(native.Relro) true]
          [_ false])
        (set!
          required
          (match row.requirement
            [(native.Required) true]
            [_ false]))))
    (for [event (& semantic.manifest.events)]
      (match (& event.payload)
        [(native.Control (native.HardeningControl row))
          (when
            (match row.feature
              [(native.Relro) true]
              [_ false])
            (set!
              required
              (match row.requirement
                [(native.Required) true]
                [_ false])))]
        [_ unit]))
    required))

(define (executable-segments [relro : bool]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64)
      (__tl_make-array
        i64
        (if relro
          9
          8))]
    (set! (array-ref out 0) (bit-or (shl pt-phdr 3) pf-r))
    (set! (array-ref out 1) (bit-or (shl pt-interp 3) pf-r))
    (fill-loads! (&mut out) 2 relro)
    out))

(define (shared-segments [relro : bool]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64)
      (__tl_make-array
        i64
        (if relro
          7
          6))]
    (fill-loads! (&mut out) 0 relro)
    out))

;; Read-only headers and tables, text, read-only data, then the writable
;; segment that starts with .dynamic. With RELRO, PT_GNU_RELRO covers
;; .dynamic like GNU ld does even when DT_DEBUG is present: ld.so stores
;; r_debug in DT_DEBUG before it applies the RELRO protection.
(define (fill-loads!
  [out : (&mut (__tl_dyn-array i64))]
  [at : i64]
  [relro : bool]) : unit
  (set! (array-ref out at) (bit-or (shl pt-load 3) pf-r))
  (set! (array-ref out (+ at 1)) (bit-or (shl pt-load 3) (bit-or pf-r pf-x)))
  (set! (array-ref out (+ at 2)) (bit-or (shl pt-load 3) pf-r))
  (set! (array-ref out (+ at 3)) (bit-or (shl pt-load 3) (bit-or pf-r pf-w)))
  (set! (array-ref out (+ at 4)) (bit-or (shl pt-dynamic 3) (bit-or pf-r pf-w)))
  (set!
    (array-ref out (+ at 5))
    (bit-or (shl pt-gnu-stack 3) (bit-or pf-r pf-w)))
  (when
    relro
    (set! (array-ref out (+ at 6)) (bit-or (shl pt-gnu-relro 3) pf-r)))
  unit)

;; PT_INTERP precedes every PT_LOAD; PT_DYNAMIC follows a writable PT_LOAD;
;; PT_GNU_RELRO is present exactly with RELRO.
(define (check-segments [p : (& l LoaderPlan)]) : LoaderResult
  (let
    [loads : i64 0]
    [writable : bool false]
    [dynamic-seen : bool false]
    [relro-seen : bool false]
    [interp-seen : bool false]
    (for [i (iterator.range 0 (array-length p.segments))]
      (let
        [segment : i64 (array-ref p.segments i)]
        [kind : i64 (segment-type segment)]
        (cond
          [(= kind pt-load)
            (+= loads 1)
            (when
              (!= (bit-and (segment-flags segment) pf-w) 0)
              (set! writable true))]
          [(= kind pt-interp)
            (when (> loads 0) (return (fail "PT_INTERP follows a PT_LOAD")))
            (set! interp-seen true)]
          [(= kind pt-dynamic)
            (unless
              writable
              (return (fail "PT_DYNAMIC outside a writable PT_LOAD")))
            (set! dynamic-seen true)]
          [(= kind pt-gnu-relro) (set! relro-seen true)]
          [else unit])))
    (cond
      [(not p.dynamic)
        (if (= (array-length p.segments) 0)
          (Ok (static-plan))
          (fail "static image with dynamic segments"))]
      [(not dynamic-seen) (fail "dynamic image without PT_DYNAMIC")]
      [(!= relro-seen p.relro)
        (fail "PT_GNU_RELRO does not match the RELRO policy")]
      [(!= interp-seen (> (string.string-length (& p.interpreter)) 0))
        (fail "PT_INTERP does not match the interpreter")]
      [else (Ok (static-plan))])))

(define (plan-output
  [semantic : (& s native.NativeLinkSemanticInput)]
  [output : (& bind.Output)]) : LoaderResult
  (unless
    (native-requirement? semantic)
    (return
      (fail "dynamic output requires a C/native requirement in the manifest")))
  (let
    [executable : bool
      (match output
        [(bind.Dso) false]
        [_ true])]
    [relro : bool (relro? semantic)]
    ;; A control replaces the profile's interpreter; `ProfileInterpreter`
    ;; keeps it.
    [interpreter : (& s native.InterpreterPolicy)
      (& semantic.profile.interpreter)]
    [interpreter-control : bool false]
    [soname : String ""]
    [runpath : String ""]
    (for [event (& semantic.manifest.events)]
      (match (& event.payload)
        [(native.Control control)
          (match control
            [(native.InterpreterControl policy)
              (set! interpreter-control true)
              (match policy
                [(native.ProfileInterpreter) unit]
                [_ (set! interpreter policy)])]
            [(native.SonameControl name) (set! soname (string.copy (& name)))]
            [(native.RpathControl _)
              (return
                (fail
                  "DT_RPATH is not supported; the profile must use DT_RUNPATH"))]
            [(native.RunpathControl path)
              (match (runpath-entry (& semantic.profile) path)
                [(Ok entry)
                  (set!
                    runpath
                    (if (= (string.string-length (& runpath)) 0)
                      entry.runpath
                      (cat.str-cat runpath ":" entry.runpath)))]
                [(Err why) (return (Err why))])]
            [_ unit])]
        [_ unit]))
    (when
      (and (not executable) interpreter-control)
      (return (fail "a shared object cannot request an interpreter")))
    (when
      (and executable (> (string.string-length (& soname)) 0))
      (return (fail "DT_SONAME requires a shared object")))
    (let
      [plan : LoaderPlan
        (if executable
          (match (interpreter-path interpreter)
            [(Ok value) value]
            [(Err why) (return (Err why))])
          (static-plan))]
      (set! plan.dynamic true)
      (set!
        plan.output
        (match output
          [(bind.Pie) (bind.Pie)]
          [(bind.DynamicExec) (bind.DynamicExec)]
          [(bind.Dso) (bind.Dso)]))
      (set! plan.soname soname)
      (set! plan.runpath runpath)
      (set! plan.relro relro)
      (set! plan.debug executable)
      (when
        relro
        (set! plan.flags dynamic.df-bind-now)
        (set! plan.flags-1 dynamic.df-1-now))
      (when
        (match output
          [(bind.Pie) true]
          [_ false])
        (set! plan.flags-1 (bit-or plan.flags-1 dynamic.df-1-pie)))
      (set!
        plan.segments
        (if executable
          (executable-segments relro)
          (shared-segments relro)))
      (match (check-segments (& plan))
        [(Ok _) (Ok plan)]
        [(Err why) (Err why)]))))

;; The loader plan of a manifest's own output kind. A static output must not
;; carry loader controls.
(define (plan [semantic : (& s native.NativeLinkSemanticInput)]) : LoaderResult
  (match (output-kind (& semantic.manifest))
    [(Dynamic output) (plan-output semantic (& output))]
    [(Static)
      (for [event (& semantic.manifest.events)]
        (match (& event.payload)
          [(native.Control
              (or
                (native.InterpreterControl _)
                (native.SonameControl _)
                (native.RunpathControl _)
                (native.RpathControl _)))
            (return (fail "a static image cannot carry loader controls"))]
          [_ unit]))
      (Ok (static-plan))]
    [(Err why) (Err why)]))

;; The loader's .dynamic rows and their .dynstr. Table builders merge these
;; with DT_NEEDED, symbol and relocation tags; the rows pass the codec.
(defstruct LoaderTable
  (strings dynamic.Dynstr)
  (entries (__tl_dyn-array dynamic.DynamicEntry)))

(define (loader-table
  [p : (& l LoaderPlan)]
  [check : (&mut dynamic.DynamicCheck)]) : LoaderTable
  (let
    [names : (__tl_dyn-array String) (__tl_make-array String 2)]
    (set! (array-ref names 0) (string.copy (& p.soname)))
    (set! (array-ref names 1) (string.copy (& p.runpath)))
    (let
      [strings : dynamic.Dynstr (dynamic.encode-dynstr (& names) check)]
      [count : i64 0]
      [rows : (__tl_dyn-array dynamic.DynamicEntry)
        (__tl_make-array dynamic.DynamicEntry 5)]
      (when
        (and check.ok (> (string.string-length (& p.soname)) 0))
        (set!
          (array-ref rows count)
          (dynamic.DynamicEntry
            dynamic.dt-soname
            (cast (array-ref strings.names 0).offset : u64)))
        (+= count 1))
      (when
        (and check.ok (> (string.string-length (& p.runpath)) 0))
        (set!
          (array-ref rows count)
          (dynamic.DynamicEntry
            dynamic.dt-runpath
            (cast (array-ref strings.names 1).offset : u64)))
        (+= count 1))
      (when
        p.debug
        (set!
          (array-ref rows count)
          (dynamic.DynamicEntry dynamic.dt-debug (cast 0 : u64)))
        (+= count 1))
      (when
        (!= p.flags (cast 0 : u64))
        (set!
          (array-ref rows count)
          (dynamic.DynamicEntry dynamic.dt-flags p.flags))
        (+= count 1))
      (when
        (!= p.flags-1 (cast 0 : u64))
        (set!
          (array-ref rows count)
          (dynamic.DynamicEntry dynamic.dt-flags-1 p.flags-1))
        (+= count 1))
      (let
        [entries : (__tl_dyn-array dynamic.DynamicEntry)
          (__tl_make-array dynamic.DynamicEntry count)]
        (for [i (iterator.range 0 count)]
          (set! (array-ref entries i) (array-ref rows i)))
        (let
          [_bytes : (__tl_dyn-array u8)
            (dynamic.encode-dynamic (& entries) check)]
          (LoaderTable strings entries))))))