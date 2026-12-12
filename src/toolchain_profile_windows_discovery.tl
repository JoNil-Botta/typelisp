;# Windows MSVC/UCRT discovery and explicit-root lowering (#7512, #7513).
;#
;# `import-layout` pins the selected library/tool files of one explicit
;# layout (a VS toolset plus SDK, or an xwin-style downloaded tree), lowers
;# them into the explicit importer's request and revalidates every pinned file
;# before returning. `vs-layout` derives that layout from one caller-selected
;# Visual Studio installation and one Windows SDK root with strict, bounded
;# version selection. Only `run-vswhere` and `probe-crt` launch anything, and
;# both require the setup-only probe authority; normal builds never call here.
(import native_link_manifest_types as n)
(import toolchain_profile_probe as probe)
(import toolchain_profile_host as host)
(import toolchain_profile_windows_import_types as t)
(import toolchain_profile_windows_import_core as wi)
(import toolchain_profile_windows_vswhere as vswhere)
(import linker_coff_object_reader as cor)
(import linker_coff_directive_reader as dr)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define max-library-bytes : i64
  268435456)
(define max-dir-entries : i64
  8192)
(define max-object-bytes : i64
  1048576)

;: One explicit layout: library directories, tool paths in role order
;: compiler, linker, archiver, assembler (`""` when absent) and versions.
(defstruct WindowsLayout
  (family t.WindowsToolFamily)
  (toolset-version String)
  (sdk-version String)
  (vc-lib String)
  (ucrt-lib String)
  (um-lib String)
  (tools (Array String 4)))

(defenum ResultLayout
  (OkLayout WindowsLayout)
  (ErrLayout String))

;: A pinned host file, the root it must stay under ("" for an explicitly
;: named tool, which may link anywhere) and its observation.
(defstruct Pin
  (host String)
  (root String)
  (facts probe.ImageFacts))

;: The lowered request with its operational binding and import outcome.
(defstruct WindowsImport
  (request t.WindowsImportRequest)
  (binding t.WindowsImportBinding)
  (outcome t.WindowsImportOutcome))

(defenum ResultImport
  (OkImport WindowsImport)
  (ErrImport String))

(defenum ResultEvidence
  (OkEvidence t.WindowsDirectiveEvidence)
  (ErrEvidence String))

;: Probe rows with the compiler identity pinned across the whole probe.
(defenum ResultEvidenceRows
  (OkEvidenceRows (__tl_dyn-array t.WindowsDirectiveEvidence) probe.ImageFacts)
  (ErrEvidenceRows String))

;; Bounded names of `dir`, or an error text in the first slot.
(define (list-dir [dir : (& str)] [names : (&mut v svec.Vec)]) : String
  (match (fs.read-dir-payload (string.copy dir) (cast 10 : u8))
    [(DirectoryError _) (str_cat.str-cat "cannot list " (string.copy dir))]
    [(DirectoryPayload entries)
      (let
        [start : i64 0]
        [length : i64 (string.string-length (& entries))]
        (for [i (iterator.range 0 (+ length 1))]
          (when
            (or
              (= i length)
              (= (cast (string.string-ref (& entries) i) : i64) 10))
            (when
              (> i start)
              (when
                (>= (svec.len names) max-dir-entries)
                (return
                  (str_cat.str-cat
                    "directory exceeds its entry cap: "
                    (string.copy dir))))
              (svec.push-ref!
                names
                (string.substring (& entries) start (- i start))))
            (set! start (+ i 1))))
        "")]))

;; The one file of `dir` whose name folds to `leaf`; Windows names are case
;; insensitive, so a case-sensitive host needs the listing. Several names are
;; admitted only as aliases of one file identity (xwin links case variants);
;; the exact name, else the least name, is chosen.
(defenum LeafResult
  (LeafFound String)
  (LeafMissing)
  (LeafError String))

(define (same-identity? [left : (& str)] [right : (& str)]) : bool
  (match (fs.file-identity left)
    [(ErrFsFileIdentity _) false]
    [(OkFsFileIdentity a)
      (match (fs.file-identity right)
        [(ErrFsFileIdentity _) false]
        [(OkFsFileIdentity b) (and (= a.device b.device) (= a.file b.file))])]))

(define (find-leaf [dir : (& str)] [leaf : (& str)]) : LeafResult
  (let
    [names : svec.Vec (svec.new)]
    [found : String ""]
    [problem : String (list-dir dir (&mut names))]
    (when (> (string.string-length (& problem)) 0) (return (LeafError problem)))
    (for [i (iterator.range 0 (svec.len (& names)))]
      (let
        [name : String (svec.get (& names) i "")]
        (when
          (string.eq (& (wi.lower (& name))) leaf)
          (cond
            [(= (string.string-length (& found)) 0) (set! found name)]
            [(not
                (same-identity?
                  (& (fs.path-join dir (& found)))
                  (& (fs.path-join dir (& name)))))
              (return
                (LeafError
                  (str_cat.str-cat
                    "ambiguous case-folded file "
                    (string.copy leaf)
                    " in "
                    (string.copy dir))))]
            [(and
                (not (string.eq (& found) leaf))
                (or
                  (string.eq (& name) leaf)
                  (sort.string-less-borrowed? (& name) (& found))))
              (set! found name)]
            [else unit]))))
    (if (> (string.string-length (& found)) 0)
      (LeafFound found)
      (LeafMissing))))

;; "" when the pinned identity `device`/`file` of `path` is a non-link entry
;; under `root`: `path` itself, or the target of a link inside the root (xwin
;; trees link case variants), or `root` is "". A bounded no-follow walk; a
;; link that escapes, or one not confirmed within the entry cap, is an error.
(define (containment-error
  [root : (& str)]
  [path : (& str)]
  [device : u64]
  [file : u64]) : String
  (when
    (or
      (= (string.string-length root) 0)
      (match (fs.try-file-kind-no-follow path)
        [(OkFsFileKind kind) (fs.file-kind-regular? kind)]
        [(ErrFsFileKind _) false]))
    (return ""))
  (let
    [dirs : svec.Vec (svec.new)]
    [next : i64 0]
    [seen : i64 0]
    (svec.push-ref! (&mut dirs) (string.copy root))
    (while (< next (svec.len (& dirs)))
      (let
        [dir : String (svec.get (& dirs) next "")]
        [names : svec.Vec (svec.new)]
        [problem : String (list-dir (& dir) (&mut names))]
        (set! next (+ next 1))
        (when (> (string.string-length (& problem)) 0) (return problem))
        (set! seen (+ seen (svec.len (& names))))
        (when
          (> seen max-dir-entries)
          (return
            (str_cat.str-cat
              "link target is not confirmed inside its root within the entry cap: "
              (string.copy path))))
        (for [i (iterator.range 0 (svec.len (& names)))]
          (let
            [entry : String
              (fs.path-join (& dir) (& (svec.get (& names) i "")))]
            (match (fs.try-file-kind-no-follow (& entry))
              [(OkFsFileKind kind)
                (cond
                  [(fs.file-kind-directory? kind)
                    (svec.push-ref! (&mut dirs) entry)]
                  [(fs.file-kind-regular? kind)
                    (match (fs.file-identity (& entry))
                      [(OkFsFileIdentity id)
                        (when
                          (and (= id.device device) (= id.file file))
                          (return ""))]
                      [(ErrFsFileIdentity _) unit])]
                  [else unit])]
              [(ErrFsFileKind _) unit])))))
    (str_cat.str-cat "file escapes its root: " (string.copy path))))

(define (hex-value [c : i64]) : i64
  (cond
    [(and (>= c 48) (<= c 57)) (- c 48)]
    [(and (>= c 97) (<= c 102)) (- c 87)]
    [else -1]))

(define (content-of [digest : (& str)]) : n.ContentIdentity
  (let
    [bytes : (Array u8 32) (make-array u8 32)]
    (for [k (iterator.range 0 32)]
      (set!
        (array-ref bytes k)
        (cast
          (bit-and
            (+
              (* 16 (hex-value (cast (string.string-ref digest (* 2 k)) : i64)))
              (hex-value (cast (string.string-ref digest (+ 1 (* 2 k))) : i64)))
            255)
          : u8)))
    (n.ContentIdentity (cast 1 : u32) bytes)))

(define (leaf-of [path : (& str)]) : String
  (let
    [length : i64 (string.string-length path)]
    [start : i64 0]
    (for [i (iterator.range 0 length)]
      (let
        [c : i64 (cast (string.string-ref path i) : i64)]
        (when (or (= c 47) (= c 92)) (set! start (+ i 1)))))
    (string.substring path start (- length start))))

(define (parent-of [path : (& str)]) : String
  (let
    [leaf : String (leaf-of path)]
    [cut : i64 (- (string.string-length path) (string.string-length (& leaf)))]
    (string.substring
      path
      0
      (if (or (<= cut 1) (and (= cut 3) (= (string.string-ref path 1) ':')))
        cut
        (- cut 1)))))

(define tool-keys : (Array String 4)
  (array "compiler" "linker" "archiver" "assembler"))

(define (tool-role [k : i64]) : t.WindowsFileRole
  (cond
    [(= k 0) (t.CompilerTool)]
    [(= k 1) (t.LinkerTool)]
    [(= k 2) (t.ArchiverTool)]
    [else (t.AssemblerTool)]))

(define (library-role [k : i64]) : t.WindowsFileRole
  (let
    [mode : t.WindowsCrtMode (wi.mode-of (- k (* 4 (/ k 4))))]
    (cond
      [(< k 4) (t.CrtStartupLib mode)]
      [(< k 8) (t.VcruntimeLib mode)]
      [(< k 12) (t.UcrtLib mode)]
      [else (t.Kernel32Lib)])))

(define (fail-import [text : String]) : ResultImport
  (ErrImport text))

;: Pin and import `layout` for the selected CRT `modes`. Every file is pinned
;: (regular, size, SHA-256, identity, contained in its root) before import
;: and re-measured after it; any change is an error. When `probed` holds the
;: compiler pin of the CRT probe that produced `evidence`, the compiler pin
;: must equal it. Host paths stay in the binding only.
(define (import-layout
  [layout : (& l WindowsLayout)]
  [modes : (& m (Array bool 4))]
  [evidence : (__tl_dyn-array t.WindowsDirectiveEvidence)]
  [probed : (& p probe.ImageFacts)]
  [profile-id : (& str)]
  [seal-tools? : bool]
  [hardening : (__tl_dyn-array n.HardeningRow)]) : ResultImport
  (let
    [dirs : (Array String 3)
      (array
        (string.copy (& layout.vc-lib))
        (string.copy (& layout.ucrt-lib))
        (string.copy (& layout.um-lib)))]
    [root-ids : (Array String 3) (array "vc-lib" "ucrt-lib" "um-lib")]
    [roles : (Array t.WindowsRootRole 3)
      (array (t.VcLibRoot) (t.UcrtLibRoot) (t.UmLibRoot))]
    [roots : (__tl_dyn-array t.WindowsImportRoot)
      (__tl_make-array t.WindowsImportRoot 7)]
    [bindings : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding 7)]
    [files : (__tl_dyn-array t.WindowsImportFile)
      (__tl_make-array t.WindowsImportFile 17)]
    [pins : (__tl_dyn-array Pin) (__tl_make-array Pin 17)]
    [root-count : i64 0]
    [file-count : i64 0]
    (when
      (and
        probed.ok
        (= (string.string-length (& (array-ref layout.tools 0))) 0))
      (return (fail-import "CRT probe evidence needs the probed compiler")))
    (for [k (iterator.range 0 3)]
      (when
        (or
          (not (fs.path-absolute? (& (array-ref dirs k))))
          (not (host.directory? (& (array-ref dirs k)))))
        (return
          (fail-import
            (str_cat.str-cat
              "library root is not an absolute directory: "
              (string.copy (& (array-ref dirs k)))))))
      (set!
        (array-ref roots k)
        (t.WindowsImportRoot
          (string.copy (& (array-ref root-ids k)))
          (array-ref roles k)))
      (set!
        (array-ref bindings k)
        (n.NativeRootBinding
          (string.copy (& (array-ref root-ids k)))
          (string.copy (& (array-ref dirs k))))))
    (set! root-count 3)
    (for [k (iterator.range 0 13)]
      (when
        (or (= k 12) (array-ref modes (- k (* 4 (/ k 4)))))
        (let
          [root : i64 (cond [(< k 8) 0] [(< k 12) 1] [else 2])]
          [stem : String (string.copy (& (array-ref wi.library-stems k)))]
          [leaf : String
            (match (find-leaf
              (& (array-ref dirs root))
              (& (str_cat.str-cat (string.copy (& stem)) ".lib")))
              [(LeafFound name) name]
              [(LeafError text) (return (fail-import text))]
              [(LeafMissing)
                (return
                  (fail-import
                    (str_cat.str-cat
                      "missing library "
                      stem
                      ".lib in "
                      (string.copy (& (array-ref dirs root))))))])]
          (set!
            (array-ref files file-count)
            (t.WindowsImportFile
              stem
              (library-role k)
              (string.copy (& (array-ref root-ids root)))
              (string.copy (& leaf))))
          (set!
            (array-ref pins file-count)
            (Pin
              (fs.path-join (& (array-ref dirs root)) (& leaf))
              (string.copy (& (array-ref dirs root)))
              (probe.image-failure "")))
          (set! file-count (+ file-count 1)))))
    (for [k (iterator.range 0 4)]
      (let
        [path (& (array-ref layout.tools k))]
        (when
          (> (string.string-length path) 0)
          (let
            [id : String
              (str_cat.str-cat
                "tool-"
                (string.copy (& (array-ref tool-keys k))))]
            (when
              (not (fs.path-absolute? path))
              (return
                (fail-import
                  (str_cat.str-cat
                    "tool path must be absolute: "
                    (string.copy path)))))
            (set!
              (array-ref roots root-count)
              (t.WindowsImportRoot (string.copy (& id)) (t.ToolRoot)))
            (set!
              (array-ref bindings root-count)
              (n.NativeRootBinding (string.copy (& id)) (parent-of path)))
            (set! root-count (+ root-count 1))
            (set!
              (array-ref files file-count)
              (t.WindowsImportFile
                (string.copy (& (array-ref tool-keys k)))
                (tool-role k)
                id
                (leaf-of path)))
            (set!
              (array-ref pins file-count)
              (Pin (string.copy path) "" (probe.image-failure "")))
            (set! file-count (+ file-count 1))))))
    (let
      [observations : (__tl_dyn-array t.WindowsFileObservation)
        (__tl_make-array t.WindowsFileObservation file-count)]
      [selected-files : (__tl_dyn-array t.WindowsImportFile)
        (__tl_make-array t.WindowsImportFile file-count)]
      [selected-roots : (__tl_dyn-array t.WindowsImportRoot)
        (__tl_make-array t.WindowsImportRoot root-count)]
      [selected-bindings : (__tl_dyn-array n.NativeRootBinding)
        (__tl_make-array n.NativeRootBinding root-count)]
      [mode-rows : (__tl_dyn-array t.WindowsImportMode)
        (__tl_make-array t.WindowsImportMode 4)]
      (for [i (iterator.range 0 root-count)]
        (set! (array-ref selected-roots i) (clone.deep (array-ref roots i)))
        (set!
          (array-ref selected-bindings i)
          (n.NativeRootBinding
            (string.copy (& (array-ref bindings i).root-id))
            (string.copy (& (array-ref bindings i).host-path)))))
      (for [i (iterator.range 0 file-count)]
        (let
          [facts : probe.ImageFacts
            (probe.measure-file (& (array-ref pins i).host) max-library-bytes)]
          (when
            (not facts.ok)
            (return
              (fail-import
                (str_cat.str-cat
                  (string.copy (& facts.reason))
                  ": "
                  (string.copy (& (array-ref pins i).host))))))
          (set!
            (array-ref observations i)
            (t.WindowsFileObservation
              (string.copy (& (array-ref files i).root-id))
              (string.copy (& (array-ref files i).relative))
              true
              (cast facts.size : u64)
              (content-of (& facts.digest))))
          (let
            [escape : String
              (containment-error
                (& (array-ref pins i).root)
                (& (array-ref pins i).host)
                facts.device
                facts.file)]
            (when
              (> (string.string-length (& escape)) 0)
              (return (fail-import escape))))
          (when
            (and
              probed.ok
              (string.eq (& (array-ref files i).root-id) "tool-compiler")
              (or
                (!= facts.size probed.size)
                (!= facts.device probed.device)
                (!= facts.file probed.file)
                (not (string.eq (& facts.digest) (& probed.digest)))))
            (return
              (fail-import
                (str_cat.str-cat
                  "compiler changed between the CRT probe and import: "
                  (string.copy (& (array-ref pins i).host))))))
          (set! (array-ref pins i).facts facts)
          (set! (array-ref selected-files i) (clone.deep (array-ref files i)))))
      (for [m (iterator.range 0 4)]
        (set!
          (array-ref mode-rows m)
          (t.WindowsImportMode
            (wi.mode-of m)
            (if (array-ref modes m)
              (t.CrtSupported)
              (t.CrtUnsupported (n.NotImplemented))))))
      (let
        [request : t.WindowsImportRequest
          (t.WindowsImportRequest
            t.windows-import-schema-version
            (string.copy profile-id)
            (cast 1 : u32)
            (match layout.family
              [(t.FamilyLlvm) (t.FamilyLlvm)]
              [_ (t.FamilyMsvc)])
            (string.copy (& layout.toolset-version))
            (string.copy (& layout.sdk-version))
            (string.copy (& layout.sdk-version))
            selected-roots
            selected-files
            mode-rows
            evidence
            (n.DebugPolicy (n.NoDebug) (n.NoBuildId) (n.NoPdb) true)
            hardening)]
        [binding : t.WindowsImportBinding
          (t.WindowsImportBinding selected-bindings observations)]
        [outcome : t.WindowsImportOutcome
          (wi.import-request (& request) (& binding) seal-tools?)]
        (for [i (iterator.range 0 file-count)]
          (let
            [pin (& (array-ref pins i))]
            [again : probe.ImageFacts
              (probe.measure-file (& pin.host) max-library-bytes)]
            (when
              (or
                (not again.ok)
                (!= again.size pin.facts.size)
                (!= again.device pin.facts.device)
                (!= again.file pin.facts.file)
                (not (string.eq (& again.digest) (& pin.facts.digest))))
              (return
                (fail-import
                  (str_cat.str-cat
                    "file changed during import: "
                    (string.copy (& pin.host))))))))
        (OkImport (WindowsImport request binding outcome))))))

;; The bytes of a small regular file, or "" when unreadable or over `cap`.
(define (read-small [path : (& str)] [cap : i64]) : String
  (match (fs.try-file-metadata path)
    [(ErrFsMetadata _) ""]
    [(OkFsMetadata metadata)
      (if (or
        (not (fs.file-kind-regular? (fs.metadata-kind metadata)))
        (> (fs.metadata-size metadata) cap))
        ""
        (match (io.try-read-file path)
          [(ErrIoBytes _) ""]
          [(OkIoBytes bytes) (byte_buf.to-string bytes)]))]))

;: The strict toolset version recorded in a default-version file: one
;: dotted-decimal line, optionally ended by LF or CRLF.
(define (default-version [text : (& str)]) : String
  (let
    [length : i64 (string.string-length text)]
    [end : i64 length]
    (when
      (and (> end 0) (= (cast (string.string-ref text (- end 1)) : i64) 10))
      (set! end (- end 1)))
    (when
      (and (> end 0) (= (cast (string.string-ref text (- end 1)) : i64) 13))
      (set! end (- end 1)))
    (let
      [line : String (string.substring text 0 end)]
      [fields : (Array i64 4) (make-array i64 4)]
      (if (= (wi.parse-version (& line) (&mut fields)) 3)
        line
        ""))))

(define (join-all [base : (& str)] [parts : (& p (Slice String))]) : String
  (let
    [path : String (string.copy base)]
    (for [part parts]
      (set! path (fs.path-join (& path) part)))
    path))

;: Derive the layout of one Visual Studio installation and one Windows SDK
;: root. Versions are the caller's exact choices, or else the recorded
;: default toolset file and the single complete SDK version present.
(define (vs-layout
  [vs-root : (& str)]
  [sdk-root : (& str)]
  [toolset : (& str)]
  [sdk : (& str)]
  [family : t.WindowsToolFamily]
  [arch : (& str)]) : ResultLayout
  (when
    (not (string.eq arch "x64"))
    (return
      (ErrLayout
        (str_cat.str-cat
          "unsupported architecture "
          (string.copy arch)
          ": only x64 host and target are admitted"))))
  (when
    (or
      (not (fs.path-absolute? vs-root))
      (not (fs.path-absolute? sdk-root))
      (not (host.directory? vs-root))
      (not (host.directory? sdk-root)))
    (return
      (ErrLayout "--vs-root and --sdk-root must name absolute directories")))
  (let
    [toolset-version : String (string.copy toolset)]
    [sdk-version : String (string.copy sdk)]
    [fields : (Array i64 4) (make-array i64 4)]
    (when
      (= (string.string-length (& toolset-version)) 0)
      (set!
        toolset-version
        (default-version
          (&
            (read-small
              (&
                (join-all
                  vs-root
                  (&
                    (array
                      "VC"
                      "Auxiliary"
                      "Build"
                      "Microsoft.VCToolsVersion.default.txt"))))
              64)))))
    (when
      (!= (wi.parse-version (& toolset-version) (&mut fields)) 3)
      (return
        (ErrLayout
          "no strict three-field toolset version from --toolset-version or Microsoft.VCToolsVersion.default.txt")))
    (when
      (= (string.string-length (& sdk-version)) 0)
      (let
        [names : svec.Vec (svec.new)]
        [problem : String
          (list-dir (& (fs.path-join sdk-root "Lib")) (&mut names))]
        [count : i64 0]
        (when
          (> (string.string-length (& problem)) 0)
          (return (ErrLayout problem)))
        (for [i (iterator.range 0 (svec.len (& names)))]
          (let
            [name : String (svec.get (& names) i "")]
            (when
              (and
                (= (wi.parse-version (& name) (&mut fields)) 4)
                (host.directory?
                  (&
                    (join-all
                      sdk-root
                      (& (array "Lib" (string.copy (& name)) "ucrt" "x64")))))
                (host.directory?
                  (&
                    (join-all
                      sdk-root
                      (& (array "Lib" (string.copy (& name)) "um" "x64")))))
                (host.directory?
                  (&
                    (join-all
                      sdk-root
                      (& (array "Include" (string.copy (& name))))))))
              (set! count (+ count 1))
              (set! sdk-version name))))
        (when
          (!= count 1)
          (return
            (ErrLayout
              (if (= count 0)
                "the SDK root has no complete x64 Windows SDK version"
                "the SDK root has several complete versions; name one with --sdk-version"))))))
    (when
      (!= (wi.parse-version (& sdk-version) (&mut fields)) 4)
      (return (ErrLayout "SDK version is not a strict four-field version")))
    (let
      [vc : String
        (join-all
          vs-root
          (& (array "VC" "Tools" "MSVC" (string.copy (& toolset-version)))))]
      [llvm : bool
        (match family
          [(t.FamilyLlvm) true]
          [_ false])]
      [bin : String
        (if llvm
          (join-all vs-root (& (array "VC" "Tools" "Llvm" "x64" "bin")))
          (join-all (& vc) (& (array "bin" "Hostx64" "x64"))))]
      [tools : (Array String 4) (array "" "" "" "")]
      (when
        (not (host.directory? (& vc)))
        (return
          (ErrLayout (str_cat.str-cat "toolset directory is missing: " vc))))
      (for [k (iterator.range 0 4)]
        (let
          [path : String
            (fs.path-join
              (& bin)
              (& (str_cat.str-cat (wi.tool-stem (+ k 13) llvm) ".exe")))]
          (when (host.regular-file? (& path)) (set! (array-ref tools k) path))))
      (OkLayout
        (WindowsLayout
          family
          toolset-version
          (string.copy (& sdk-version))
          (join-all (& vc) (& (array "lib" "x64")))
          (join-all
            sdk-root
            (& (array "Lib" (string.copy (& sdk-version)) "ucrt" "x64")))
          (join-all
            sdk-root
            (& (array "Lib" (string.copy (& sdk-version)) "um" "x64")))
          tools)))))

;: Run the trusted, caller-named vswhere with the fixed argv and an empty
;: environment, then parse and select one installation.
(define (run-vswhere
  [authority : probe.ProbeAuthority]
  [path : (& str)]
  [scratch : (& str)]
  [family : (& f t.WindowsToolFamily)]
  [prerelease : bool]
  [wanted : (& str)]) : vswhere.ResultVsInstance
  (let
    [limits : probe.ProbeLimits (probe.default-limits)]
    (set! limits.probe-count 1)
    (set! limits.stdout-bytes 8388608)
    (match (probe.open-session authority path scratch limits (svec.new))
      [(ErrProbeSession failure)
        (vswhere.ErrVsInstance (probe.failure-message (& failure)))]
      [(OkProbeSession opened)
        (with
          ([session opened probe.cleanup-probe-session])
          (match (probe.run
            (&mut session)
            (&
              (probe.request
                (vswhere.vswhere-argv family prerelease)
                (svec.new)
                (svec.new)
                "")))
            [(ProbeErr failure)
              (vswhere.ErrVsInstance (probe.failure-message (& failure)))]
            [(ProbeOk transcript)
              (match (probe.finish (& session))
                [(ErrProbeProvenance failure)
                  (vswhere.ErrVsInstance (probe.failure-message (& failure)))]
                [(OkProbeProvenance _)
                  (match (vswhere.parse-instances
                    (& (byte_buf.to-string transcript.stdout))
                    family
                    prerelease)
                    [(ErrVsInstances text) (vswhere.ErrVsInstance text)]
                    [(OkVsInstances instances)
                      (vswhere.select-instance (& instances) wanted)])])]))])))

;: Typed `.drectve` evidence of one compile-only probe object: exactly one
;: checked AMD64 object with exactly one `.drectve`, holding only
;: `/DEFAULTLIB` and `/FAILIFMISMATCH` rows. The importer judges the rows.
(define (object-evidence [mode : i64] [data : (& d (__tl_dyn-array u8))]) : ResultEvidence
  (match (cor.read data (& (cor.default-limits)))
    [(Object object)
      (let
        [found : i64 -1]
        (for [i (iterator.range 0 object.sections.len)]
          (when
            (string.eq (& (array-ref object.sections.slots i).name) ".drectve")
            (when
              (>= found 0)
              (return
                (ErrEvidence "probe object has more than one .drectve section")))
            (set! found i)))
        (when
          (< found 0)
          (return (ErrEvidence "probe object has no .drectve section")))
        (let
          [h (& (array-ref object.sections.slots found))]
          [section : dr.CoffDirectiveSection
            (dr.CoffDirectiveSection
              "probe"
              (+ found 1)
              ".drectve"
              h.characteristics
              h.relocation-count
              h.line-count)]
          (match (dr.read-directives
            (& section)
            data
            h.offset
            h.size
            (& (dr.default-limits)))
            [(Err error) (ErrEvidence (string.copy (& error.message)))]
            [(Ok records)
              (let
                [libs : svec.Vec (svec.new)]
                [mismatches : svec.Vec (svec.new)]
                (for [i (iterator.range 0 records.len)]
                  (match (& (array-ref records.slots i).directive)
                    [(DefaultLib name)
                      (svec.push-ref! (&mut libs) (string.copy name))]
                    [(FailIfMismatch key value)
                      (svec.push-ref!
                        (&mut mismatches)
                        (str_cat.str-cat
                          (string.copy key)
                          "="
                          (string.copy value)))]
                    [_
                      (return
                        (ErrEvidence
                          (str_cat.str-cat
                            "probe object carries an unexpected directive: "
                            (string.copy
                              (& (array-ref records.slots i).spelling)))))]))
                (OkEvidence
                  (t.WindowsDirectiveEvidence
                    (wi.mode-of mode)
                    (host.to-array (& libs))
                    (host.to-array (& mismatches)))))])))]
    [(ShortImport)
      (ErrEvidence "probe output is an import member, not an object")]
    [(Failed error) (ErrEvidence (cor.describe (& error)))]))

(define probe-source : String
  "int typelisp_probe(void) { return 0; }\n")

(define (mode-switch [mode : i64]) : String
  (cond [(= mode 0) "/MD"] [(= mode 1) "/MDd"] [(= mode 2) "/MT"] [else "/MTd"]))

(define (probe-mode
  [session : (&mut probe.ProbeSession)]
  [private : (& str)]
  [mode : i64]) : ResultEvidence
  (let
    [source : String (fs.path-join private "probe.c")]
    [object : String
      (fs.path-join private (& (str_cat.str-cat (wi.mode-key mode) ".obj")))]
    [argv : svec.Vec (svec.new)]
    [fixed : (Array String 3) (array "/c" "/nologo" "/TC")]
    (for [item (& fixed)]
      (svec.push-ref! (&mut argv) (string.copy item)))
    (svec.push-ref! (&mut argv) (mode-switch mode))
    (svec.push-ref!
      (&mut argv)
      (str_cat.str-cat "/Fo" (string.copy (& object))))
    (svec.push-ref! (&mut argv) source)
    (let
      [result : ResultEvidence
        (match (probe.run
          session
          (& (probe.request argv (svec.new) (svec.new) "")))
          [(ProbeErr failure) (ErrEvidence (probe.failure-message (& failure)))]
          [(ProbeOk _)
            (if (> (fs.file-size (& object)) max-object-bytes)
              (ErrEvidence "probe object exceeds its byte cap")
              (match (io.try-read-file (& object))
                [(ErrIoBytes _) (ErrEvidence "probe object cannot be read")]
                [(OkIoBytes bytes)
                  (object-evidence mode (& (byte_buf.to-array bytes)))]))])]
      (match (fs.try-remove-file-if-exists (& object))
        [(OkIoUnit) result]
        [(ErrIoUnit _) (ErrEvidence "probe object could not be removed")]))))

;: Run the fixed four-mode compile-only CRT probe matrix with the pinned
;: compiler in a private directory under `scratch`, removed on every path.
;: The rows come with the compiler pin the session held from acquisition to
;: its final revalidation; `import-layout` requires its own pin to equal it.
(define (probe-crt
  [authority : probe.ProbeAuthority]
  [compiler : (& str)]
  [scratch : (& str)]
  [modes : (& m (Array bool 4))]) : ResultEvidenceRows
  (when
    (not (fs.path-absolute? scratch))
    (return (ErrEvidenceRows "scratch directory must be absolute")))
  (match (fs.try-create-temp-dir-in scratch "typelisp-crt-probe")
    [(ErrIoString _)
      (ErrEvidenceRows
        "a private probe directory could not be created in scratch")]
    [(OkIoString private)
      (let
        [source : String (fs.path-join (& private) "probe.c")]
        [limits : probe.ProbeLimits (probe.default-limits)]
        [rows : (__tl_dyn-array t.WindowsDirectiveEvidence)
          (__tl_make-array t.WindowsDirectiveEvidence 0)]
        [error : String ""]
        [compiler-facts : probe.ImageFacts (probe.image-failure "")]
        (set! limits.probe-count 4)
        (if (not (host.write-new (& source) (& probe-source)))
          (set! error "the probe source could not be created")
          (match (probe.open-session
            authority
            compiler
            (& private)
            limits
            (svec.new))
            [(ErrProbeSession failure)
              (set! error (probe.failure-message (& failure)))]
            [(OkProbeSession opened)
              (with
                ([session opened probe.cleanup-probe-session])
                (let
                  [count : i64 0]
                  (for [m (iterator.range 0 4)]
                    (when (array-ref modes m) (set! count (+ count 1))))
                  (set! rows (__tl_make-array t.WindowsDirectiveEvidence count))
                  (set! count 0)
                  (for [m (iterator.range 0 4)]
                    (when
                      (and
                        (array-ref modes m)
                        (= (string.string-length (& error)) 0))
                      (match (probe-mode (&mut session) (& private) m)
                        [(ErrEvidence text) (set! error text)]
                        [(OkEvidence row)
                          (set! (array-ref rows count) row)
                          (set! count (+ count 1))])))
                  (match (probe.finish (& session))
                    [(ErrProbeProvenance failure)
                      (when
                        (= (string.string-length (& error)) 0)
                        (set! error (probe.failure-message (& failure))))]
                    [(OkProbeProvenance _)
                      (set!
                        compiler-facts
                        (probe.ImageFacts
                          true
                          ""
                          session.pinned.size
                          (string.copy (& session.pinned.digest))
                          session.pinned.device
                          session.pinned.file))])))]))
        (let
          [cleaned : bool
            (and
              (match (fs.try-remove-file-if-exists (& source))
                [(OkIoUnit) true]
                [(ErrIoUnit _) false])
              (match (fs.try-remove-dir (& private))
                [(OkIoUnit) true]
                [(ErrIoUnit _) false]))]
          (cond
            [(> (string.string-length (& error)) 0) (ErrEvidenceRows error)]
            [(not cleaned)
              (ErrEvidenceRows
                "the private probe directory could not be removed")]
            [else (OkEvidenceRows rows compiler-facts)])))]))

(define (hex [content : (& c n.ContentIdentity)]) : String
  (let
    [digits : String "0123456789abcdef"]
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [k (iterator.range 0 32)]
      (let
        [b : i64 (cast (array-ref content.sha256 k) : i64)]
        (text_buf.append! out (string.substring (& digits) (/ b 16) 1))
        (text_buf.append!
          out
          (string.substring (& digits) (- b (* 16 (/ b 16))) 1))))
    (text_buf.render out)))

(define (reason-key [reason : (& r n.CapabilityReason)]) : String
  (match reason
    [(n.Implemented) "implemented"]
    [(n.CompilerFreestandingOnly) "compiler-freestanding-only"]
    [(n.TargetMismatch) "target-mismatch"]
    [(n.RequiresSealedRuntime) "requires-sealed-runtime"]
    [(n.RequiresTargetConsumer) "requires-target-consumer"]
    [(n.NotImplemented) "not-implemented"]
    [(n.ExternalAdapterOnly) "external-adapter-only"]
    [(n.UnsupportedHardening) "unsupported-hardening"]))

;: Canonical text of an import: request facts, pinned files, every
;: profile's identity, and the operational root bindings last.
(define (render [value : (& v WindowsImport)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    [request (& value.request)]
    (text_buf.append!
      out
      (str_cat.str-cat
        "schema 1\nfamily "
        (match request.family
          [(t.FamilyLlvm) "llvm"]
          [_ "msvc"])
        "\ntoolset "
        (string.copy (& request.toolset-version))
        "\nsdk "
        (string.copy (& request.sdk-version))
        "\n"))
    (for [i (iterator.range 0 (array-length (& request.files)))]
      (let
        [file (& (array-ref request.files i))]
        [seen (& (array-ref value.binding.observations i))]
        (text_buf.append!
          out
          (str_cat.str-cat
            "file "
            (string.copy (& file.id))
            " "
            (string.copy (& file.root-id))
            " "
            (host.quoted (& file.relative))
            " size "
            (string.int->string (cast seen.size : i64))
            " sha256 "
            (hex (& seen.content))
            "\n"))))
    (match (& value.outcome)
      [(t.ErrWindowsImport error)
        (text_buf.append!
          out
          (str_cat.str-cat
            "error "
            (string.copy (& error.field))
            ": "
            (string.copy (& error.detail))
            "\n"))]
      [(t.OkWindowsImport result)
        (for [i (iterator.range 0 (array-length (& result.profiles)))]
          (let
            [row (& (array-ref result.profiles i))]
            [key : String
              (wi.profile-mode
                (wi.mode-index (& row.mode))
                (% i wi.output-count))]
            (text_buf.append!
              out
              (match (& row.status)
                [(t.WindowsProfile profile frame identity)
                  (str_cat.str-cat
                    "profile "
                    (string.copy (& profile.id))
                    " bytes "
                    (string.int->string (array-length frame))
                    " sha256 "
                    (hex identity)
                    "\n")]
                [(t.WindowsNotSupported reason)
                  (str_cat.str-cat
                    "profile "
                    key
                    " unsupported "
                    (reason-key reason)
                    "\n")]))))])
    (for [i (iterator.range 0 (array-length (& value.binding.roots)))]
      (let
        [row (& (array-ref value.binding.roots i))]
        (text_buf.append!
          out
          (str_cat.str-cat
            "root "
            (string.copy (& row.root-id))
            " "
            (host.quoted (& row.host-path))
            "\n"))))
    (text_buf.render out)))

;: Whether the import produced profiles; its error text otherwise.
(define (import-error [value : (& v WindowsImport)]) : String
  (match (& value.outcome)
    [(t.ErrWindowsImport error)
      (str_cat.str-cat
        (string.copy (& error.field))
        ": "
        (string.copy (& error.detail)))]
    [(t.OkWindowsImport _) ""]))