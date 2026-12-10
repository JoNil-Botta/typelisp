;# Pure no-execution import of an explicit x86-64 Linux glibc/musl inventory
;# into validated NativeToolchainProfile rows (#7510). Every fact comes from the
;# typed request and the caller's observation table; nothing is probed, run or
;# read here. Each supported mode becomes its own `<id>.<mode>` profile checked
;# by core.validate; support is never inherited from another mode.
(import native_link_manifest_types as n)
(import native_link_manifest_core as core)
(import native_link_manifest_codec as codec)
(import native_link_manifest_builder as builder)
(import toolchain_profile_linux_import_types as t)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)

(define max-roots : i64
  16)
(define max-files : i64
  64)
(define max-rows : i64
  32)
(define max-observations : i64
  256)
(define max-evidence-files : i64
  16)
(define mode-count : i64
  6)

(defenum Check
  (OkCheck)
  (ErrCheck t.LinuxImportError))

(defenum ModeResult
  (OkMode t.LinuxModeOutcome)
  (ErrMode t.LinuxImportError))

(define (fail [reason : t.LinuxImportReason] [field : String] [detail : String]) : Check
  (ErrCheck (t.LinuxImportError reason field detail)))

;; Role indices 0..16 are the fixed runtime files, 17 a driver-added runtime
;; library, 18..21 tools.
(define (role-index [role : (& r t.LinuxFileRole)]) : i64
  (match role
    [(t.Crt1) 0]
    [(t.Scrt1) 1]
    [(t.Rcrt1) 2]
    [(t.Crti) 3]
    [(t.Crtn) 4]
    [(t.CrtBegin) 5]
    [(t.CrtBeginS) 6]
    [(t.CrtBeginT) 7]
    [(t.CrtEnd) 8]
    [(t.CrtEndS) 9]
    [(t.LibcArchive) 10]
    [(t.LibcShared) 11]
    [(t.LibcNonshared) 12]
    [(t.Libgcc) 13]
    [(t.LibgccEh) 14]
    [(t.LibgccShared) 15]
    [(t.Loader) 16]
    [(t.DriverRuntimeLibrary) 17]
    [(t.Assembler) 18]
    [(t.Archiver) 19]
    [(t.Linker) 20]
    [(t.Driver) 21]))

(define first-tool-role : i64
  18)

;: The role index of a driver-added runtime library.
(define runtime-library-role : i64
  17)

;: The runtime libraries a driver may add beyond the fixed schedule, by
;: `-l` name. Each is a runtime row, archive or shared object by its leaf.
(define (driver-runtime-library-names) : (Array String 1)
  (array "atomic"))

;: Whether `leaf` names an admitted driver runtime library: `lib<name>.a` or
;: `lib<name>.so[.<version>]`.
(define (driver-runtime-library? [leaf : (& s str)]) : bool
  (let
    [names : (Array String 1) (driver-runtime-library-names)]
    (any? [i (iterator.range 0 1)]
      (let
        [stem : String
          (str_cat.str-cat "lib" (string.copy (& (array-ref names i))))]
        (or
          (string.eq leaf (& (str_cat.str-cat (string.copy (& stem)) ".a")))
          (string.eq leaf (& (str_cat.str-cat (string.copy (& stem)) ".so")))
          (string.is-string-prefix-at
            leaf
            (& (str_cat.str-cat (string.copy (& stem)) ".so."))
            0))))))

;: 0 object, 1 archive, 2 shared object, 3 executable, by role and, for a
;: driver runtime library, by its leaf.
(define (file-kind [file : (& f t.LinuxImportFile)]) : i64
  (let
    [role : i64 (role-index (& file.role))]
    [name : String (leaf (& file.relative))]
    [n : i64 (string.string-length (& name))]
    (if (= role runtime-library-role)
      (if (and
        (>= n 2)
        (string.eq (& (string.substring (& name) (- n 2) 2)) ".a"))
        1
        2)
      (role-kind role))))

;; The root role each file role lives in: 0 sysroot (crt1/Scrt1/rcrt1,
;; crti/crtn, libc files, loader, and libgcc_s.so.1, which distributions
;; install in the system library directory beside libc), 1 compiler runtime
;; (crtbegin*/crtend*, libgcc.a, libgcc_eh.a), 2 tools.
(define (role-root [role : i64]) : i64
  (cond
    [(>= role first-tool-role) 2]
    [(or (and (>= role 5) (<= role 9)) (and (>= role 13) (<= role 14))) 1]
    [else 0]))

(define (role-leaf [role : i64] [musl : bool]) : String
  (cond
    [(= role 0) "crt1.o"]
    [(= role 1) "Scrt1.o"]
    [(= role 2) "rcrt1.o"]
    [(= role 3) "crti.o"]
    [(= role 4) "crtn.o"]
    [(= role 5) "crtbegin.o"]
    [(= role 6) "crtbeginS.o"]
    [(= role 7) "crtbeginT.o"]
    [(= role 8) "crtend.o"]
    [(= role 9) "crtendS.o"]
    [(= role 10) "libc.a"]
    [(= role 11)
      (if musl
        "libc.so"
        "libc.so.6")]
    [(= role 12) "libc_nonshared.a"]
    [(= role 13) "libgcc.a"]
    [(= role 14) "libgcc_eh.a"]
    [(= role 15) "libgcc_s.so.1"]
    [(= role 16)
      (if musl
        "ld-musl-x86_64.so.1"
        "ld-linux-x86-64.so.2")]
    [else ""]))

;; 0 object, 1 archive, 2 shared object, 3 executable.
(define (role-kind [role : i64]) : i64
  (cond
    [(<= role 9) 0]
    [(or (= role 10) (= role 12) (= role 13) (= role 14)) 1]
    [(< role first-tool-role) 2]
    [else 3]))

(define (observed-kind [kind : (& k t.LinuxObservedKind)]) : i64
  (match kind
    [(t.ObservedObject) 0]
    [(t.ObservedArchive) 1]
    [(t.ObservedSharedObject) 2]
    [(t.ObservedExecutable) 3]
    [(t.ObservedSymlink) 4]
    [(t.ObservedOther) 5]))

(define (native-file-kind [kind : i64]) : n.NativeFileKind
  (match kind
    [0 (n.ObjectFile)]
    [1 (n.StaticArchiveFile)]
    [_ (n.SharedObjectFile)]))

(define (mode-index [kind : (& k t.LinuxModeKind)]) : i64
  (match kind
    [(t.ModeRelocatable) 0]
    [(t.ModeDynNonPie) 1]
    [(t.ModePie) 2]
    [(t.ModeStatic) 3]
    [(t.ModeStaticPie) 4]
    [(t.ModeDso) 5]))

(define (mode-kind [mode : i64]) : t.LinuxModeKind
  (cond
    [(= mode 0) (t.ModeRelocatable)]
    [(= mode 1) (t.ModeDynNonPie)]
    [(= mode 2) (t.ModePie)]
    [(= mode 3) (t.ModeStatic)]
    [(= mode 4) (t.ModeStaticPie)]
    [else (t.ModeDso)]))

(define (mode-key [mode : i64]) : String
  (cond
    [(= mode 0) "relocatable"]
    [(= mode 1) "dyn-nonpie"]
    [(= mode 2) "pie"]
    [(= mode 3) "static"]
    [(= mode 4) "static-pie"]
    [else "dso"]))

(define (mode-output [mode : i64]) : n.NativeOutputKind
  (cond
    [(= mode 0) (n.Relocatable)]
    [(= mode 1) (n.DynamicExecutable)]
    [(= mode 2) (n.PieExecutable)]
    [(= mode 3) (n.StaticExecutable)]
    [(= mode 4) (n.StaticPieExecutable)]
    [else (n.ElfSharedObject)]))

(define (executable-mode? [mode : i64]) : bool
  (and (>= mode 1) (<= mode 4)))

(define (dynamic-mode? [mode : i64]) : bool
  (or (= mode 1) (= mode 2) (= mode 5)))

(define (position-index [position : (& p n.InputPosition)]) : i64
  (match position
    [(n.StartupInput) 0]
    [(n.EndInput) 1]
    [(n.DefaultInput) 2]
    [(n.RuntimeInput) 3]))

(define (position-key [position : i64]) : String
  (cond
    [(= position 0) "startup"]
    [(= position 1) "end"]
    [(= position 2) "default"]
    [else "runtime"]))

;; The exact ordered role schedule of one mode at one position; -1 pads.
;; glibc's dynamic default rows are its libc.so GROUP script (libc.so.6,
;; libc_nonshared.a, the loader for __tls_get_addr). musl's libc.so is the
;; loader itself (Alpine ships libc.so as a symlink to it). Profile inputs
;; have no groups, so static runtime rows repeat libc.a after libgcc_eh for
;; its dl_iterate_phdr, as GCC's --start-group -lgcc -lgcc_eh -lc does.
(define (expected-roles [mode : i64] [musl : bool] [position : i64]) : (Array
    i64
    3)
  (cond
    [(= mode 0) (array -1 -1 -1)]
    [(= position 0)
      (cond
        [(= mode 1) (array 0 3 5)]
        [(= mode 2) (array 1 3 6)]
        [(= mode 3) (array 0 3 7)]
        [(= mode 4) (array 2 3 6)]
        [else (array 3 6 -1)])]
    [(= position 1)
      (if (or (= mode 1) (= mode 3))
        (array 8 4 -1)
        (array 9 4 -1))]
    [(= position 2)
      (cond
        [(or (= mode 3) (= mode 4)) (array 10 -1 -1)]
        [musl (array 16 -1 -1)]
        [else (array 11 12 16)])]
    [else
      (if (or (= mode 3) (= mode 4))
        (array 13 14 10)
        (array 13 15 -1))]))

(define (evidence-index [kind : (& k t.LinuxEvidenceKind)]) : i64
  (match kind
    [(t.TlsEvidence) 0]
    [(t.IfuncEvidence) 1]
    [(t.ConstructorEvidence) 2]
    [(t.UnwindEvidence) 3]))

(define (evidence-key [index : i64]) : String
  (cond
    [(= index 0) "tls"]
    [(= index 1) "ifunc"]
    [(= index 2) "constructors"]
    [else "unwind"]))

(define (leaf [text : (& s str)]) : String
  (let
    [length : i64 (string.string-length text)]
    [start : i64 0]
    (for [i (iterator.range 0 length)]
      (when (= (cast (string.string-ref text i) : i64) 47) (set! start (+ i 1))))
    (string.substring text start (- length start))))

;: An absolute runtime path without its leading `/`: the relative spelling
;: an ExplicitInterpreter carries (PT_INTERP renders it as `/` + relative).
(define (runtime-relative [text : (& s str)]) : String
  (string.substring text 1 (- (string.string-length text) 1)))

(define (file-index [request : (& r t.LinuxImportRequest)] [id : (& s str)]) : i64
  (for [i (iterator.range 0 (array-length (& request.files)))]
    (when (string.eq (& (array-ref request.files i).id) id) (return i)))
  -1)

(define (root-index [request : (& r t.LinuxImportRequest)] [id : (& s str)]) : i64
  (for [i (iterator.range 0 (array-length (& request.roots)))]
    (when (string.eq (& (array-ref request.roots i).id) id) (return i)))
  -1)

(define (root-kind [request : (& r t.LinuxImportRequest)] [root : i64]) : i64
  (match (array-ref request.roots root).role
    [(t.SysrootRoot) 0]
    [(t.CompilerRuntimeRoot) 1]
    [(t.ToolsRoot) 2]))

(define (check-header [request : (& r t.LinuxImportRequest)]) : Check
  (when
    (!= request.schema-version t.linux-import-schema-version)
    (return
      (fail
        (t.UnknownSchemaVersion)
        "request.schema-version"
        "only linux import schema v1 is defined")))
  (when
    (or
      (> (array-length (& request.roots)) max-roots)
      (> (array-length (& request.files)) max-files)
      (> (array-length (& request.modes)) mode-count)
      (> (array-length (& request.evidence)) 4))
    (return
      (fail (t.LimitExceeded) "request" "request rows exceed the import bounds")))
  (when
    (not
      (and
        (match request.target
          [(n.LinuxX86_64) true]
          [_ false])
        (match request.abi
          [(n.SysVAMD64) true]
          [_ false])))
    (return
      (fail
        (t.InvalidTarget)
        "request.target"
        "linux import requires x86-64 Linux with the SysV AMD64 ABI")))
  (let
    [musl : bool
      (match request.runtime
        [(t.LinuxMusl) true]
        [_ false])]
    [own : String
      (if musl
        "x86_64-unknown-linux-musl"
        "x86_64-unknown-linux-gnu")]
    [other : String
      (if musl
        "x86_64-unknown-linux-gnu"
        "x86_64-unknown-linux-musl")]
    (when
      (string.eq (& request.target-triple) (& other))
      (return
        (fail
          (t.MixedRuntimeFamily)
          "request.target-triple"
          "target triple names the other libc family")))
    (when
      (not (string.eq (& request.target-triple) (& own)))
      (return
        (fail
          (t.InvalidTarget)
          "request.target-triple"
          "target triple is not an x86-64 Linux libc triple"))))
  (OkCheck))

(define (check-roots
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]) : Check
  (when
    (> (array-length (& binding.roots)) max-roots)
    (return
      (fail (t.LimitExceeded) "binding.roots" "root bindings exceed the bound")))
  (let
    [counts : (Array i64 3) (make-array i64 3)]
    (for [i (iterator.range 0 (array-length (& request.roots)))]
      (let
        [kind : i64 (root-kind request i)]
        (set! (array-ref counts kind) (+ (array-ref counts kind) 1))))
    (when
      (or (!= (array-ref counts 0) 1) (!= (array-ref counts 1) 1))
      (return
        (fail
          (t.InvalidRoot)
          "request.roots.role"
          "exactly one sysroot and one compiler runtime root are required"))))
  (for [i (iterator.range 0 (array-length (& request.roots)))]
    (let
      [id : (& r str) (& (array-ref request.roots i).id)]
      [bound : i64 0]
      (when
        (not (core.id? id))
        (return
          (fail
            (t.InvalidRoot)
            "request.roots.id"
            "root id is not an identifier")))
      (when
        (!= (root-index request id) i)
        (return (fail (t.InvalidRoot) "request.roots.id" "duplicate root id")))
      (for [j (iterator.range 0 (array-length (& binding.roots)))]
        (when
          (string.eq id (& (array-ref binding.roots j).root-id))
          (set! bound (+ bound 1))))
      (when
        (!= bound 1)
        (return
          (fail
            (t.UnboundRoot)
            "binding.roots"
            (str_cat.str-cat
              "root must be bound exactly once: "
              (string.copy id)))))))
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

;; Returns the observation index agreeing with file `index` or an error.
(define (check-observation
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]
  [index : i64]
  [slot : (&mut s i64)]) : Check
  (let
    [file : (& r t.LinuxImportFile) (& (array-ref request.files index))]
    [found : i64 -1]
    (for [j (iterator.range 0 (array-length (& binding.observations)))]
      (let
        [row : (& b t.LinuxFileObservation)
          (& (array-ref binding.observations j))]
        (when
          (and
            (string.eq (& row.root-id) (& file.root-id))
            (string.eq (& row.relative) (& file.relative)))
          (when
            (>= found 0)
            (let
              [first : (& b t.LinuxFileObservation)
                (& (array-ref binding.observations found))]
              [same : bool
                (and
                  (=
                    (observed-kind (& first.kind))
                    (observed-kind (& row.kind)))
                  (= first.size row.size)
                  (=
                    first.content.algorithm-version
                    row.content.algorithm-version))]
              (for [k (iterator.range 0 32)]
                (when
                  (!=
                    (array-ref first.content.sha256 k)
                    (array-ref row.content.sha256 k))
                  (set! same false)))
              (return
                (if same
                  (fail
                    (t.DuplicateObservation)
                    "binding.observations"
                    (str_cat.str-cat
                      "file observed more than once: "
                      (string.copy (& file.id))))
                  (fail
                    (t.ContentMutation)
                    "binding.observations"
                    (str_cat.str-cat
                      "file observations disagree: "
                      (string.copy (& file.id))))))))
          (set! found j))))
    (when
      (< found 0)
      (return
        (fail
          (t.MissingObservation)
          "binding.observations"
          (str_cat.str-cat
            "selected file has no observation: "
            (string.copy (& file.id))))))
    (when
      (!=
        (observed-kind (& (array-ref binding.observations found).kind))
        (file-kind file))
      (return
        (fail
          (t.ObservationMismatch)
          "binding.observations.kind"
          (str_cat.str-cat
            "observed kind disagrees with file role: "
            (string.copy (& file.id))))))
    (set! (deref slot) found)
    (OkCheck)))

(define (check-files
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]
  [observed : (&mut o (__tl_dyn-array i64))]) : Check
  (when
    (> (array-length (& binding.observations)) max-observations)
    (return
      (fail
        (t.LimitExceeded)
        "binding.observations"
        "observations exceed the bound")))
  (let
    [musl : bool
      (match request.runtime
        [(t.LinuxMusl) true]
        [_ false])]
    (for [i (iterator.range 0 (array-length (& request.files)))]
      (let
        [file : (& r t.LinuxImportFile) (& (array-ref request.files i))]
        [role : i64 (role-index (& file.role))]
        [root : i64 (root-index request (& file.root-id))]
        (when
          (not (core.id? (& file.id)))
          (return
            (fail
              (t.InvalidFile)
              "request.files.id"
              "file id is not an identifier")))
        (when
          (!= (file-index request (& file.id)) i)
          (return (fail (t.InvalidFile) "request.files.id" "duplicate file id")))
        (when
          (< root 0)
          (return
            (fail
              (t.InvalidFile)
              "request.files.root-id"
              (str_cat.str-cat
                "file names an undeclared root: "
                (string.copy (& file.id))))))
        (when
          (not (core.relative? (& file.relative)))
          (return
            (fail
              (t.PathTraversal)
              "request.files.relative"
              (str_cat.str-cat
                "path is not a normalized non-escaping relative path: "
                (string.copy (& file.id))))))
        (when
          (if (= role runtime-library-role)
            (> (root-kind request root) 1)
            (!= (root-kind request root) (role-root role)))
          (return
            (fail
              (t.InvalidFile)
              "request.files.root-id"
              (str_cat.str-cat
                "file lives in a root of the wrong role: "
                (string.copy (& file.id))))))
        (for [j (iterator.range 0 i)]
          (let
            [prior : (& r t.LinuxImportFile) (& (array-ref request.files j))]
            (when
              (and
                (= (role-index (& prior.role)) role)
                (!= role runtime-library-role))
              (return
                (fail
                  (t.DuplicateRow)
                  "request.files.role"
                  (str_cat.str-cat
                    "role is selected twice: "
                    (string.copy (& file.id))))))
            (when
              (and
                (string.eq (& prior.root-id) (& file.root-id))
                (string.eq (& prior.relative) (& file.relative)))
              (return
                (fail
                  (t.InvalidFile)
                  "request.files.relative"
                  (str_cat.str-cat
                    "path is selected twice: "
                    (string.copy (& file.id))))))))
        (when
          (and musl (= role 12))
          (return
            (fail
              (t.MixedRuntimeFamily)
              "request.files.role"
              "libc_nonshared is a glibc file")))
        (when
          (and
            (= role runtime-library-role)
            (not (driver-runtime-library? (& (leaf (& file.relative))))))
          (return
            (fail
              (t.InvalidFile)
              "request.files.relative"
              (str_cat.str-cat
                "file is not an admitted driver runtime library: "
                (string.copy (& file.id))))))
        (when
          (and (< role first-tool-role) (!= role runtime-library-role))
          (let
            [name : String (leaf (& file.relative))]
            (when
              (not (string.eq (& name) (& (role-leaf role musl))))
              (return
                (if (string.eq (& name) (& (role-leaf role (not musl))))
                  (fail
                    (t.MixedRuntimeFamily)
                    "request.files.relative"
                    (str_cat.str-cat
                      "file belongs to the other libc family: "
                      (string.copy (& file.id))))
                  (fail
                    (t.InvalidFile)
                    "request.files.relative"
                    (str_cat.str-cat
                      "file leaf does not name its role: "
                      (string.copy (& file.id)))))))))
        (try
          (check-observation request binding i (&mut (array-ref observed i))))))
    (for [j (iterator.range 0 (array-length (& binding.observations)))]
      (let
        [row : (& b t.LinuxFileObservation)
          (& (array-ref binding.observations j))]
        [selected : bool false]
        (for [i (iterator.range 0 (array-length (& request.files)))]
          (when
            (and
              (string.eq
                (& row.root-id)
                (& (array-ref request.files i).root-id))
              (string.eq
                (& row.relative)
                (& (array-ref request.files i).relative)))
            (set! selected true)))
        (unless
          selected
          (return
            (fail
              (t.ObservationMismatch)
              "binding.observations"
              (str_cat.str-cat
                "observation matches no selected file: "
                (string.copy (& row.relative)))))))))
  (OkCheck))

(define (tool-identities
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]
  [observed : (& o (__tl_dyn-array i64))]
  [out : (&mut t (__tl_dyn-array n.ProfileTool))]) : Check
  (let
    [count : i64 0]
    [found : (Array i64 4) (array -1 -1 -1 -1)]
    (for [i (iterator.range 0 (array-length (& request.files)))]
      (let
        [role : i64 (role-index (& (array-ref request.files i).role))]
        (when
          (>= role first-tool-role)
          (set! (array-ref found (- role first-tool-role)) i)
          (set! count (+ count 1)))))
    (for [k (iterator.range 0 3)]
      (when
        (< (array-ref found k) 0)
        (return
          (fail
            (t.InvalidTool)
            "request.files.role"
            "assembler, archiver and linker identities are required"))))
    (let
      [tools : (__tl_dyn-array n.ProfileTool)
        (__tl_make-array n.ProfileTool count)]
      [next : i64 0]
      (for [k (iterator.range 0 4)]
        (let
          [i : i64 (array-ref found k)]
          (when
            (>= i 0)
            (let
              [file : (& r t.LinuxImportFile) (& (array-ref request.files i))]
              [seen : (& b t.LinuxFileObservation)
                (& (array-ref binding.observations (array-ref observed i)))]
              (set!
                (array-ref tools next)
                (n.ProfileTool
                  (string.copy (& file.id))
                  (match k
                    [0 (n.AssemblerRole)]
                    [1 (n.ArchiverRole)]
                    [2 (n.LinkerRole)]
                    [_ (n.DriverRole)])
                  (string.copy (& file.root-id))
                  (string.copy (& file.relative))
                  seen.size
                  (clone.deep seen.content)))
              (set! next (+ next 1))))))
      (set! (deref out) tools)))
  (OkCheck))

(define (check-evidence [request : (& r t.LinuxImportRequest)]) : Check
  (let
    [seen : (Array bool 4) (make-array bool 4)]
    [musl : bool
      (match request.runtime
        [(t.LinuxMusl) true]
        [_ false])]
    (for [i (iterator.range 0 (array-length (& request.evidence)))]
      (let
        [row : (& r t.LinuxEvidenceRow) (& (array-ref request.evidence i))]
        [k : i64 (evidence-index (& row.kind))]
        [field : String (str_cat.str-cat "request.evidence." (evidence-key k))]
        (when
          (array-ref seen k)
          (return (fail (t.InvalidEvidence) field "duplicate evidence row")))
        (set! (array-ref seen k) true)
        (when
          (> (array-length (& row.file-ids)) max-evidence-files)
          (return
            (fail (t.LimitExceeded) field "evidence cites too many files")))
        (match row.support
          [(n.Supported _)
            (when
              (= (array-length (& row.file-ids)) 0)
              (return
                (fail
                  (t.MissingEvidence)
                  field
                  "supported capability cites no evidence file")))
            (when
              (= (array-length (& row.modes)) 0)
              (return
                (fail
                  (t.MissingEvidence)
                  field
                  "supported capability names no mode")))
            (for [j (iterator.range 0 (array-length (& row.modes)))]
              (for [m (iterator.range 0 j)]
                (when
                  (=
                    (mode-index (& (array-ref row.modes j)))
                    (mode-index (& (array-ref row.modes m))))
                  (return (fail (t.InvalidEvidence) field "mode named twice")))))
            (when
              (and musl (= k 1))
              (return
                (fail
                  (t.InvalidEvidence)
                  field
                  "musl has no IFUNC contract; IFUNC cannot be supported")))]
          [(n.Unsupported (n.Implemented))
            (return
              (fail
                (t.InvalidEvidence)
                field
                "unsupported evidence cannot use the Implemented reason"))]
          [_ unit])
        (for [j (iterator.range 0 (array-length (& row.file-ids)))]
          (let
            [file : i64 (file-index request (& (array-ref row.file-ids j)))]
            (when
              (or
                (< file 0)
                (>=
                  (role-index (& (array-ref request.files file).role))
                  first-tool-role))
              (return
                (fail
                  (t.InvalidEvidence)
                  field
                  "evidence must cite a selected runtime file")))))))
    (for [k (iterator.range 0 4)]
      (when
        (not (array-ref seen k))
        (return
          (fail
            (t.MissingEvidence)
            (str_cat.str-cat "request.evidence." (evidence-key k))
            "every TLS/IFUNC/constructor/unwind row must be declared")))))
  (OkCheck))

(define (check-rows
  [request : (& r t.LinuxImportRequest)]
  [mode : i64]
  [support : (& s t.LinuxModeSupport)]) : Check
  (let
    [musl : bool
      (match request.runtime
        [(t.LinuxMusl) true]
        [_ false])]
    [rows : i64 (array-length (& support.rows))]
    [prefix : String (str_cat.str-cat "request.modes." (mode-key mode))]
    (when
      (> rows max-rows)
      (return (fail (t.LimitExceeded) prefix "mode rows exceed the bound")))
    (when
      (and (!= mode 0) (= rows 0))
      (return
        (fail
          (t.EmptySupportedMode)
          prefix
          "supported linking mode declares no start/end/default/runtime rows")))
    (for [i (iterator.range 0 rows)]
      (when
        (< (file-index request (& (array-ref support.rows i).file-id)) 0)
        (return
          (fail
            (t.UndeclaredRow)
            prefix
            (str_cat.str-cat
              "row names an undeclared file: "
              (string.copy (& (array-ref support.rows i).file-id))))))
      ;; A driver runtime library is a runtime row of a final link, and only
      ;; an archive in a static one; it sits outside the fixed schedule.
      (let
        [file : (& r t.LinuxImportFile)
          (&
            (array-ref
              request.files
              (file-index request (& (array-ref support.rows i).file-id))))]
        (when
          (= (role-index (& file.role)) runtime-library-role)
          (when
            (or
              (= mode 0)
              (!= (position-index (& (array-ref support.rows i).position)) 3))
            (return
              (fail
                (t.SwappedRow)
                prefix
                "a driver runtime library is only a runtime row of a final link")))
          (when
            (and (or (= mode 3) (= mode 4)) (!= (file-kind file) 1))
            (return
              (fail
                (t.InvalidMode)
                prefix
                "a static link admits only archive driver runtime libraries"))))
        (when
          (and (array-ref support.rows i).as-needed (!= (file-kind file) 2))
          (return
            (fail
              (t.InvalidMode)
              prefix
              "only a shared object row is as-needed")))))
    (for [position (iterator.range 0 4)]
      (let
        [expected : (Array i64 3) (expected-roles mode musl position)]
        [actual : (Array i64 32) (make-array i64 32)]
        [count : i64 0]
        [wanted : i64 0]
        (for [i (iterator.range 0 rows)]
          (let
            [row : (& s t.LinuxModeRow) (& (array-ref support.rows i))]
            (when
              (and
                (= (position-index (& row.position)) position)
                (!=
                  (role-index
                    (&
                      (array-ref
                        request.files
                        (file-index request (& row.file-id))).role))
                  runtime-library-role))
              (set!
                (array-ref actual count)
                (role-index
                  (&
                    (array-ref
                      request.files
                      (file-index request (& row.file-id))).role)))
              (set! count (+ count 1)))))
        (for [k (iterator.range 0 3)]
          (when (>= (array-ref expected k) 0) (set! wanted (+ wanted 1))))
        (let
          [same : bool (= count wanted)]
          [field : String
            (str_cat.str-cat
              (string.copy (& prefix))
              "."
              (position-key position))]
          (for [k (iterator.range 0 wanted)]
            (when
              (and same (!= (array-ref actual k) (array-ref expected k)))
              (set! same false)))
          (unless
            same
            (for [a (iterator.range 0 count)]
              (for [b (iterator.range 0 a)]
                (when
                  (= (array-ref actual a) (array-ref actual b))
                  (return
                    (fail
                      (t.DuplicateRow)
                      field
                      "a file role is scheduled twice")))))
            (for [k (iterator.range 0 wanted)]
              (let
                [present : bool false]
                (for [a (iterator.range 0 count)]
                  (when
                    (= (array-ref actual a) (array-ref expected k))
                    (set! present true)))
                (unless
                  present
                  (return
                    (fail
                      (t.MissingRow)
                      field
                      (str_cat.str-cat
                        "required row is missing: "
                        (role-leaf (array-ref expected k) musl)))))))
            (return
              (fail
                (t.SwappedRow)
                field
                "rows are not the exact ordered schedule of this mode")))))))
  (match support.interpreter
    [(t.NoLinuxInterpreter)
      (when
        (or (= mode 1) (= mode 2))
        (return
          (fail
            (t.InvalidInterpreter)
            "request.modes.interpreter"
            "dynamic executable requires the loader interpreter")))]
    [(t.LoaderFile id spelling)
      (let
        [file : i64 (file-index request (& id))]
        (when
          (not (or (= mode 1) (= mode 2)))
          (return
            (fail
              (t.InvalidInterpreter)
              "request.modes.interpreter"
              "only dynamic executables name an interpreter")))
        (when
          (or
            (< file 0)
            (!= (role-index (& (array-ref request.files file).role)) 16))
          (return
            (fail
              (t.InvalidInterpreter)
              "request.modes.interpreter"
              "interpreter must name the selected loader file")))
        (when
          (not
            (and
              (> (string.string-length (& spelling)) 1)
              (= (cast (string.string-ref (& spelling) 0) : i64) 47)
              (core.relative? (& (runtime-relative (& spelling))))
              (string.eq
                (& (leaf (& spelling)))
                (&
                  (role-leaf
                    16
                    (match request.runtime
                      [(t.LinuxMusl) true]
                      [_ false]))))))
          (return
            (fail
              (t.InvalidInterpreter)
              "request.modes.interpreter"
              "interpreter spelling is not an absolute normalized path to the libc loader"))))])
  (when
    (!=
      (executable-mode? mode)
      (not
        (match support.entry
          [(n.NoEntry) true]
          [_ false])))
    (return
      (fail
        (t.InvalidEntry)
        "request.modes.entry"
        "executables name an entry; relocatable and DSO modes use NoEntry")))
  (OkCheck))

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

;; Evidence row `k` is supported in a mode only when the row names that mode
;; and one of its cited files is a row of that mode; evidence is never copied
;; across modes.
(define (mode-evidence
  [request : (& r t.LinuxImportRequest)]
  [support : (& s t.LinuxModeSupport)]
  [mode : i64]
  [k : i64]) : n.CapabilitySupport
  (for [i (iterator.range 0 (array-length (& request.evidence)))]
    (let
      [row : (& r t.LinuxEvidenceRow) (& (array-ref request.evidence i))]
      (when
        (= (evidence-index (& row.kind)) k)
        (match row.support
          [(n.Supported _)
            (unless
              (any? [j (iterator.range 0 (array-length (& row.modes)))]
                (= (mode-index (& (array-ref row.modes j))) mode))
              (return (n.Unsupported (n.NotImplemented))))
            (for [j (iterator.range 0 (array-length (& row.file-ids)))]
              (for [m (iterator.range 0 (array-length (& support.rows)))]
                (when
                  (string.eq
                    (& (array-ref row.file-ids j))
                    (& (array-ref support.rows m).file-id))
                  (return (clone.deep row.support)))))
            (return (n.Unsupported (n.NotImplemented)))]
          [_ (return (clone.deep row.support))]))))
  (n.Unsupported (n.NotImplemented)))

;; Only rows backed by this mode's schedule, the debug policy, the declared
;; search roots or this mode's evidence are supported; everything else stays
;; unsupported with a reason.
(define (capability-support
  [kind : (& k n.CapabilityKind)]
  [mode : i64]
  [dwarf : bool]
  [searchable : bool]
  [evidence : (& e (Array n.CapabilitySupport 4))]) : n.CapabilitySupport
  (let
    [output : n.NativeOutputKind (mode-output mode)]
    [index : i64 (core.capability-index kind)]
    (match kind
      [(or (n.ObjectInputs) (n.ArchiveInputs)) (n.Supported (n.Implemented))]
      [(n.SharedInputs)
        (if (dynamic-mode? mode)
          (n.Supported (n.Implemented))
          (n.Unsupported (n.RequiresTargetConsumer)))]
      [(or (n.ImportLibraryInputs) (n.CodeView) (n.DelayLoad) (n.SystemImports)
           (n.OutputPeDll) (n.OutputImportLibrary))
        (n.Unsupported (n.TargetMismatch))]
      [(n.LibrarySearch)
        (if (and searchable (!= mode 0))
          (n.Supported (n.Implemented))
          (n.Unsupported (n.RequiresTargetConsumer)))]
      [(n.Tls) (clone.deep (array-ref evidence 0))]
      [(n.Ifunc) (clone.deep (array-ref evidence 1))]
      [(n.Constructors) (clone.deep (array-ref evidence 2))]
      [(n.Unwind) (clone.deep (array-ref evidence 3))]
      [(n.Dwarf)
        (if dwarf
          (n.Supported (n.Implemented))
          (n.Unsupported (n.RequiresTargetConsumer)))]
      [(n.OutputFreestandingStatic)
        (n.Unsupported (n.CompilerFreestandingOnly))]
      [_
        (if (=
          index
          (core.capability-index (& (core.output-capability (& output)))))
          (n.Supported (n.Implemented))
          (n.Unsupported (n.RequiresTargetConsumer)))])))

;; The runtime contract, then each distinct helper contract a required
;; hardening row of this mode names.
(define (mode-identities
  [contract : (& c str)]
  [support : (& s t.LinuxModeSupport)]) : (__tl_dyn-array String)
  (let
    [helpers : (Array String 9) (make-array String 9)]
    [count : i64 0]
    (for [i (iterator.range 0 (array-length (& support.hardening)))]
      (let
        [row : (& s n.HardeningRow) (& (array-ref support.hardening i))]
        (when
          (and
            (match row.requirement
              [(n.Required) true]
              [_ false])
            (< count 9)
            (not
              (any? [k (iterator.range 0 count)]
                (string.eq (& (array-ref helpers k)) (& row.helper-id)))))
          (set! (array-ref helpers count) (string.copy (& row.helper-id)))
          (+= count 1))))
    (let
      [out : (__tl_dyn-array String) (__tl_make-array String (+ count 1))]
      (set! (array-ref out 0) (string.copy contract))
      (for [k (iterator.range 0 count)]
        (set! (array-ref out (+ k 1)) (string.copy (& (array-ref helpers k)))))
      out)))

(define (mode-profile
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]
  [observed : (& o (__tl_dyn-array i64))]
  [tools : (& t (__tl_dyn-array n.ProfileTool))]
  [mode : i64]
  [support : (& s t.LinuxModeSupport)]) : n.NativeToolchainProfile
  (let
    [musl : bool
      (match request.runtime
        [(t.LinuxMusl) true]
        [_ false])]
    [contract : String
      (if musl
        "typelisp.musl-runtime.v1"
        "typelisp.glibc-runtime.v1")]
    [id : String
      (str_cat.str-cat (string.copy (& request.profile-id)) "." (mode-key mode))]
    [root-count : i64 0]
    [file-count : i64 0]
    [startup : bool false]
    (set! root-count (array-length (& request.roots)))
    (for [i (iterator.range 0 (array-length (& request.files)))]
      (when
        (< (role-index (& (array-ref request.files i).role)) first-tool-role)
        (set! file-count (+ file-count 1))))
    (let
      [outputs : (__tl_dyn-array n.NativeOutputKind)
        (__tl_make-array n.NativeOutputKind 1)]
      [roots : (__tl_dyn-array n.LogicalRoot)
        (__tl_make-array n.LogicalRoot root-count)]
      [files : (__tl_dyn-array n.ProfileFile)
        (__tl_make-array n.ProfileFile file-count)]
      [inputs : (__tl_dyn-array n.ProfileInput)
        (__tl_make-array n.ProfileInput (array-length (& support.rows)))]
      [identities : (__tl_dyn-array String)
        (mode-identities (& contract) support)]
      [capabilities : (__tl_dyn-array n.CapabilityRow)
        (__tl_make-array n.CapabilityRow 35)]
      [kinds : (Array n.CapabilityKind 35) (capability-kinds)]
      [evidence : (Array n.CapabilitySupport 4)
        (array
          (mode-evidence request support mode 0)
          (mode-evidence request support mode 1)
          (mode-evidence request support mode 2)
          (mode-evidence request support mode 3))]
      [dwarf : bool
        (match request.debug.form
          [(n.DwarfDebug) true]
          [_ false])]
      [interpreter : n.InterpreterPolicy (n.NoInterpreter)]
      [next : i64 0]
      (set! (array-ref outputs 0) (mode-output mode))
      (for [i (iterator.range 0 (array-length (& request.roots)))]
        (set!
          (array-ref roots i)
          (n.LogicalRoot
            (string.copy (& (array-ref request.roots i).id))
            (n.UnspecifiedContent))))
      (set! next 0)
      (for [i (iterator.range 0 (array-length (& request.files)))]
        (let
          [file : (& r t.LinuxImportFile) (& (array-ref request.files i))]
          [role : i64 (role-index (& file.role))]
          (when
            (< role first-tool-role)
            (let
              [path : n.NativePathRef
                (n.NativePathRef
                  (string.copy (& file.root-id))
                  (string.copy (& file.relative))
                  (native-file-kind (file-kind file))
                  (n.ExactContent
                    (clone.deep
                      (array-ref binding.observations (array-ref observed i)).content)))]
              (match support.interpreter
                [(t.LoaderFile loader spelling)
                  (when
                    (string.eq (& loader) (& file.id))
                    (set!
                      interpreter
                      (n.ExplicitInterpreter
                        (n.NativePathRef
                          (string.copy (& path.root-id))
                          (runtime-relative (& spelling))
                          (clone.deep path.kind)
                          (clone.deep path.content)))))]
                [_ unit])
              (set!
                (array-ref files next)
                (n.ProfileFile (string.copy (& file.id)) path))
              (set! next (+ next 1))))))
      (for [i (iterator.range 0 (array-length (& support.rows)))]
        (let
          [row : (& s t.LinuxModeRow) (& (array-ref support.rows i))]
          (when (= (position-index (& row.position)) 0) (set! startup true))
          (set!
            (array-ref inputs i)
            (n.ProfileInput
              (clone.deep row.position)
              (string.copy (& row.file-id))
              row.as-needed
              (n.ProfileRowOrigin (string.copy (& id)) "inputs" (cast i : u64))))))
      (for [k (iterator.range 0 35)]
        (let
          [kind : n.CapabilityKind (clone.deep (array-ref kinds k))]
          [value : n.CapabilitySupport
            (capability-support
              (& kind)
              mode
              dwarf
              (> (array-length (& request.search-roots)) 0)
              (& evidence))]
          [helper : String
            (match value
              [(n.Supported _) (string.copy (& contract))]
              [_ ""])]
          (set!
            (array-ref capabilities k)
            (n.CapabilityRow
              kind
              value
              "typelisp.native-link.capability.v1"
              helper))))
      (n.NativeToolchainProfile
        n.profile-schema-version
        (cast 0 : u32)
        id
        request.profile-version
        (n.LinuxX86_64)
        (string.copy (& request.target-triple))
        (n.SysVAMD64)
        (if musl
          (n.MuslRuntime)
          (n.GlibcRuntime))
        (clone.deep request.runtime-floor)
        outputs
        roots
        files
        inputs
        (clone.deep (deref tools))
        (if (= mode 0)
          (__tl_make-array n.ProfileSearchRoot 0)
          (clone.deep request.search-roots))
        identities
        (clone.deep support.entry)
        (if startup
          (n.ProfileStartup)
          (n.NoStartup))
        (n.WindowsImagePolicy
          (n.NoWindowsSubsystem)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64)
          (cast 0 : u64))
        interpreter
        (__tl_make-array n.SystemImport 0)
        (clone.deep request.debug)
        capabilities
        (clone.deep support.hardening)))))

;; Admit one mode profile through the common validator against a minimal
;; manifest carrying only the explicit v1 controls. Validation encodes the
;; profile once; that frame and the manifest's checked digest are the result.
(define (admit-profile [profile : n.NativeToolchainProfile] [mode : i64]) : ModeResult
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    [events : builder.NativeEventBuilder (builder.event-builder 32)]
    [output : n.NativeOutputKind (mode-output mode)]
    (builder.append-profile-controls!
      (&mut events)
      (& profile)
      (& output)
      (& limits))
    (when
      (= mode 5)
      (builder.append!
        (&mut events)
        (n.ProfileRowOrigin
          (string.copy (& profile.id))
          "soname"
          (cast 0 : u64))
        (n.Control
          (n.SonameControl
            (str_cat.str-cat "lib" (string.copy (& profile.id)) ".so")))))
    (match (builder.finish
      events
      (& profile)
      (mode-output mode)
      "toolchain-profile-import"
      (__tl_make-array n.LogicalRoot 0)
      (n.HermeticInputs)
      (& limits))
      [(builder.BuildRejected text)
        (ErrMode
          (t.LinuxImportError (t.ProfileInvalid) "profile.controls" text))]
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
          (when
            (not validation.ok)
            (return
              (ErrMode
                (t.LinuxImportError
                  (t.ProfileInvalid)
                  (if (> validation.count 0)
                    (clone.deep (array-ref validation.diagnostics 0).field)
                    "profile")
                  (if (> validation.count 0)
                    (clone.deep (array-ref validation.diagnostics 0).detail)
                    "profile validation incomplete")))))
          (OkMode
            (t.LinuxModeOutcome
              (mode-kind mode)
              (t.ModeProfile
                (clone.deep input.profile)
                (byte_buf.to-array frame)
                (clone.deep input.manifest.profile.content)))))])))

(define (import-mode
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]
  [observed : (& o (__tl_dyn-array i64))]
  [tools : (& t (__tl_dyn-array n.ProfileTool))]
  [mode : i64]) : ModeResult
  (let
    [found : i64 -1]
    [field : String (str_cat.str-cat "request.modes." (mode-key mode))]
    (for [i (iterator.range 0 (array-length (& request.modes)))]
      (when
        (= (mode-index (& (array-ref request.modes i).kind)) mode)
        (when
          (>= found 0)
          (return
            (ErrMode
              (t.LinuxImportError
                (t.InvalidMode)
                field
                "mode is declared twice"))))
        (set! found i)))
    (when
      (< found 0)
      (return
        (ErrMode
          (t.LinuxImportError
            (t.InvalidMode)
            field
            "every mode must be declared supported or unsupported"))))
    (match (array-ref request.modes found).contract
      [(t.ModeUnsupported (n.Implemented))
        (ErrMode
          (t.LinuxImportError
            (t.InvalidMode)
            field
            "unsupported mode cannot use the Implemented reason"))]
      [(t.ModeUnsupported reason)
        (OkMode
          (t.LinuxModeOutcome
            (mode-kind mode)
            (t.ModeNotSupported (t.DeclaredUnsupported (clone.deep reason)))))]
      [(t.ModeSupported support)
        (match (check-rows request mode (& support))
          [(ErrCheck error) (ErrMode error)]
          [(OkCheck)
            (admit-profile
              (mode-profile request binding observed tools mode (& support))
              mode)])])))

(define (import-request
  [request : (& r t.LinuxImportRequest)]
  [binding : (& b t.LinuxImportBinding)]) : t.LinuxImportOutcome
  (try (check-header request))
  (try (check-roots request binding))
  (let
    [observed : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length (& request.files)))]
    [tools : (__tl_dyn-array n.ProfileTool) (__tl_make-array n.ProfileTool 0)]
    [modes : (__tl_dyn-array t.LinuxModeOutcome)
      (__tl_make-array t.LinuxModeOutcome mode-count)]
    (try (check-files request binding (&mut observed)))
    (try (tool-identities request binding (& observed) (&mut tools)))
    (try (check-evidence request))
    (for [mode (iterator.range 0 mode-count)]
      (match (import-mode request binding (& observed) (& tools) mode)
        [(ErrMode error) (return (t.ErrLinuxImport error))]
        [(OkMode outcome) (set! (array-ref modes mode) outcome)]))
    (t.OkLinuxImport (t.LinuxImportResult modes))))