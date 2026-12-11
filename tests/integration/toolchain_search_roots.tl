;; Discovered `-L` directories sealed as profile default search roots (#7511)
;; on a fake Arch merged-usr tree: an in-root directory becomes a row
;; beneath the deepest admitted root, an out-of-root one its own pinned
;; `search-N` root, later spellings of one directory are dropped, relative,
;; non-directory and missing operands and final links that disagree are
;; per-mode reasons, use-time revalidation rejects a search directory that
;; changed after import, and the explicit importer refuses malformed search
;; rows and files placed in a search root. No installed toolchain is needed.
(import toolchain_profile_linux_discovery_types as d)
(import toolchain_profile_linux_discovery_parse as parse)
(import toolchain_profile_linux_discovery_import as discovery_import)
(import toolchain_profile_linux_import_types as t)
(import toolchain_profile_linux_import as linux_import)
(import toolchain_profile_revalidate as rv)
(import native_link_manifest_types as n)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)

(define failures : i64
  0)

(define (check! [ok : bool] [message : String]) : unit
  (unless ok (io.eprintln "{}" message) (set! failures (+ failures 1))))

(define (sh! [script : String]) : unit
  (check!
    (match (process.output
      (process.command
        "/bin/sh"
        (process.args-cons "-c" (process.args-single (string.copy (& script))))))
      [(process.OkProcessOutput out) (= out.status 0)]
      [_ false])
    (str_cat.str-cat "fixture script failed: " script)))

(define gcc-dir : String
  "/usr/lib/gcc/x86_64-pc-linux-gnu/16")

;; A stub: an ELF64 identification with `e-type` (1 object, 2 executable,
;; 3 shared object), or the archive magic when `e-type` is 0, then `tag`.
(define (put! [root : (& str)] [relative : (& str)] [e-type : i64]) : unit
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    [ident : (Array i64 6) (array 127 69 76 70 2 1)]
    (if (= e-type 0)
      (set! buf (byte_buf.append-string buf "!<arch>\n"))
      (for [i (iterator.range 0 18)]
        (set!
          buf
          (byte_buf.push
            buf
            (cast
              (cond [(< i 6) (array-ref ident i)] [(= i 16) e-type] [else 0])
              : u8)))))
    (set! buf (byte_buf.append-string buf (string.copy relative)))
    (check!
      (io.result-unit-ok?
        (io.try-write-file
          (& (str_cat.str-cat (string.copy root) (string.copy relative)))
          (byte_buf.as-bytes (& buf))))
      (str_cat.str-cat "cannot write " (string.copy relative)))))

(define (text! [root : (& str)] [relative : (& str)] [text : String]) : unit
  (let
    [body : String (expand (& text) root)]
    (check!
      (io.result-unit-ok?
        (io.try-write-file
          (& (str_cat.str-cat (string.copy root) (string.copy relative)))
          (byte_buf.str-as-bytes (& body))))
      (str_cat.str-cat "cannot write " (string.copy relative)))))

(define (replace-all [text : String] [old : (& str)] [new : (& str)]) : String
  (let
    [out : String text]
    (while (string.contains (& out) old)
      (set! out (string.replace out (string.copy old) (string.copy new))))
    out))

(define (expand [text : (& str)] [root : (& str)]) : String
  (replace-all
    (replace-all (string.copy text) "@PROBE@" (& (probe-dir root)))
    "@ROOT@"
    root))

(define (probe-dir [root : (& str)]) : String
  (str_cat.str-cat (string.copy root) "/probe"))

;; Arch's merged-usr layout with GCC 16, plus `usr/lib/extra`,
;; `usr/lib/extra2` and `opt/libs` for the search-root cases.
(define (make-tree [root : (& str)]) : unit
  (sh!
    (str_cat.str-cat
      "set -e; cd '"
      (string.copy root)
      "'; mkdir -p usr/bin usr/lib/extra usr/lib/extra2 opt/libs ."
      (string.copy (& gcc-dir))
      "; ln -s usr/lib lib; ln -s usr/lib lib64; ln -s lib usr/lib64"))
  (for [tool (array "/usr/bin/gcc" "/usr/bin/as" "/usr/bin/ld" "/usr/bin/ar")]
    (put! root (& tool) 2))
  (for [name (array "crt1.o" "Scrt1.o" "crti.o" "crtn.o")]
    (put! root (& (str_cat.str-cat "/usr/lib/" (string.copy (& name)))) 1))
  (for [name (array "libc.so.6" "ld-linux-x86-64.so.2" "libgcc_s.so.1")]
    (put! root (& (str_cat.str-cat "/usr/lib/" (string.copy (& name)))) 3))
  (put! root "/usr/lib/libc_nonshared.a" 0)
  (text!
    root
    "/usr/lib/libc.so"
    "OUTPUT_FORMAT(elf64-x86-64)\nGROUP ( @ROOT@/usr/lib/libc.so.6 @ROOT@/usr/lib/libc_nonshared.a  AS_NEEDED ( @ROOT@/usr/lib/ld-linux-x86-64.so.2 ) )\n")
  (put! root (& (str_cat.str-cat (string.copy (& gcc-dir)) "/collect2")) 2)
  (for [name (array "crtbegin.o" "crtbeginS.o" "crtend.o" "crtendS.o")]
    (put!
      root
      (& (str_cat.str-cat (string.copy (& gcc-dir)) "/" (string.copy (& name))))
      1))
  (put! root (& (str_cat.str-cat (string.copy (& gcc-dir)) "/libgcc.a")) 0)
  (text!
    root
    (& (str_cat.str-cat (string.copy (& gcc-dir)) "/libgcc_s.so"))
    "GROUP ( libgcc_s.so.1 -lgcc )\n")
  (text!
    root
    (& (str_cat.str-cat (string.copy (& gcc-dir)) "/libgcc_s_asneeded.so"))
    "INPUT ( AS_NEEDED ( -lgcc_s ) )\n"))

;; GCC 16's own `-L` list: the compiler-runtime directory and `/usr/lib`
;; under six spellings, then the fixture's in-root and out-of-root extras.
(define arch-dirs : String
  "-L@ROOT@/usr/lib/gcc/x86_64-pc-linux-gnu/16 -L@ROOT@/usr/lib/gcc/x86_64-pc-linux-gnu/16/../../../../lib -L@ROOT@/lib/../lib -L@ROOT@/usr/lib/../lib -L@ROOT@/usr/lib/gcc/x86_64-pc-linux-gnu/16/../../.. -L@ROOT@/lib -L@ROOT@/usr/lib -L@ROOT@/usr/lib/extra -L@ROOT@/opt/libs")

;; A recorded GCC 16 `-###` line for the non-PIE (`pie` false) or PIE link
;; with `dirs` as its `-L` operands.
(define (transcript [pie : bool] [dirs : (& str)]) : String
  (str_cat.str-cat
    " @ROOT@/usr/lib/gcc/x86_64-pc-linux-gnu/16/collect2 --build-id --eh-frame-hdr \"--hash-style=gnu\" -m elf_x86_64 -dynamic-linker @ROOT@/lib64/ld-linux-x86-64.so.2 "
    (if pie
      "-pie "
      "")
    "-o @PROBE@/typelisp-probe.out @ROOT@/usr/lib/"
    (if pie
      "Scrt1.o"
      "crt1.o")
    " @ROOT@/usr/lib/crti.o @ROOT@/usr/lib/gcc/x86_64-pc-linux-gnu/16/"
    (if pie
      "crtbeginS.o "
      "crtbegin.o ")
    (string.copy dirs)
    " @PROBE@/typelisp-probe.o -lgcc -lgcc_s_asneeded -lc -lgcc -lgcc_s_asneeded @ROOT@/usr/lib/gcc/x86_64-pc-linux-gnu/16/"
    (if pie
      "crtendS.o"
      "crtend.o")
    " @ROOT@/usr/lib/crtn.o\n"))

(define (plan-of [mode : d.LinuxOutputMode] [text : (& str)] [root : (& str)]) : d.DiscoveredLinkPlan
  (let
    [probe : String (probe-dir root)]
    (match (parse.single-command (& (expand text root)))
      [(TokensErr reason)
        (d.DiscoveredLinkPlan mode false reason (__tl_make-array d.LinkArg 0))]
      [(TokensOk tokens)
        (match (parse.link-args
          (& tokens)
          (& (str_cat.str-cat (string.copy (& probe)) "/typelisp-probe.o"))
          (& (str_cat.str-cat (string.copy (& probe)) "/typelisp-probe.out"))
          (& probe))
          [(LinkArgsErr reason)
            (d.DiscoveredLinkPlan
              mode
              false
              reason
              (__tl_make-array d.LinkArg 0))]
          [(LinkArgsOk rows) (d.DiscoveredLinkPlan mode true "" rows)])])))

(define (file-of [path : String]) : d.DiscoveredFile
  (let
    [seen : discovery_import.Measured
      (discovery_import.measure
        (& (fs.dirname (& path)))
        (& (fs.basename (& path)))
        3)]
    (d.DiscoveredFile
      path
      (cast seen.size : i64)
      (discovery_import.hex (& seen.content.sha256)))))

(define (tool [root : (& str)] [relative : (& str)]) : d.DiscoveredTool
  (d.ToolResolved
    (file-of (str_cat.str-cat (string.copy root) (string.copy relative)))))

;; Only the non-PIE and PIE links are probed; the other modes are
;; unsupported plans.
(define (request [root : (& str)] [non-pie : (& str)] [pie : (& str)]) : d.LinuxDiscoveredImportRequest
  (let
    [plans : (__tl_dyn-array d.DiscoveredLinkPlan)
      (__tl_make-array d.DiscoveredLinkPlan 6)]
    [modes : (Array d.LinuxOutputMode 6) (d.output-modes)]
    (for [i (iterator.range 0 6)]
      (set!
        (array-ref plans i)
        (let
          [mode : d.LinuxOutputMode
            (replace! (array-ref modes i) (d.ModeRelocatable))]
          (cond
            [(= i 1) (plan-of mode non-pie root)]
            [(= i 2) (plan-of mode pie root)]
            [else
              (d.DiscoveredLinkPlan
                mode
                false
                "not probed by this fixture"
                (__tl_make-array d.LinkArg 0))]))))
    (d.LinuxDiscoveredImportRequest
      d.discovered-request-schema
      (d.DialectGcc)
      (file-of (str_cat.str-cat (string.copy root) "/usr/bin/gcc"))
      "x86_64-pc-linux-gnu"
      "16.2.1"
      ""
      (d.RuntimeGlibc)
      (str_cat.str-cat (string.copy root) "/lib64/ld-linux-x86-64.so.2")
      (__tl_make-array String 0)
      (__tl_make-array String 0)
      (tool root "/usr/bin/as")
      (tool root "/usr/bin/ld")
      (tool root "/usr/bin/ar")
      plans
      (d.DiscoveryMetrics 0 0 0))))

(define (floor) : n.RuntimeVersion
  (n.RuntimeVersion (cast 2 : u32) (cast 17 : u32) (cast 0 : u32)))

(define (plan-with [root : (& str)] [non-pie : (& str)] [pie : (& str)]) : discovery_import.ResultImportPlan
  (discovery_import.plan-import
    (& (request root (& (transcript false non-pie)) (& (transcript true pie))))
    (floor)
    "fixture.gcc"))

;; The reason the PIE mode of a plan with `dirs` (non-PIE keeps the Arch
;; list) is unsupported, or empty.
(define (pie-reason [root : (& str)] [dirs : (& str)]) : String
  (match (plan-with root (& arch-dirs) dirs)
    [(OkImportPlan plan) (string.copy (& (array-ref plan.reasons 2)))]
    [(ErrImportPlan message) (str_cat.str-cat "plan-import: " message)]))

(define (starts-with? [text : (& str)] [prefix : (& str)]) : bool
  (and
    (>= (string.string-length text) (string.string-length prefix))
    (string.eq
      (& (string.substring text 0 (string.string-length prefix)))
      prefix)))

(define (ends-with? [text : (& str)] [suffix : (& str)]) : bool
  (let
    [n : i64 (string.string-length text)]
    [m : i64 (string.string-length suffix)]
    (and (>= n m) (string.eq (& (string.substring text (- n m) m)) suffix))))

(define (rows-text [rows : (& (__tl_dyn-array n.ProfileSearchRoot))]) : String
  (let
    [out : String ""]
    (for [i (iterator.range 0 (array-length rows))]
      (set!
        out
        (str_cat.str-cat
          out
          " "
          (string.copy (& (array-ref (deref rows) i).root-id))
          ":"
          (string.copy (& (array-ref (deref rows) i).relative)))))
    out))

(define (binding-host [plan : (& discovery_import.ImportPlan)] [id : (& str)]) : String
  (for [i (iterator.range 0 (array-length (& plan.roots)))]
    (when
      (string.eq (& (array-ref plan.roots i).root-id) id)
      (return (string.copy (& (array-ref plan.roots i).host-path)))))
  "")

(define (pie-profile [plan : (& discovery_import.ImportPlan)]) : n.NativeToolchainProfile
  (match (discovery_import.import-plan plan)
    [(OkImportRun run)
      (match run.outcome
        [(OkLinuxImport result)
          (match (& (array-ref result.modes 2).status)
            [(ModeProfile profile _ _) (clone.deep (deref profile))]
            [_ (io.panic "the PIE mode imported no profile")])]
        [(ErrLinuxImport error)
          (io.panic
            (&
              (str_cat.str-cat
                "importer: "
                (string.copy (& error.field))
                ": "
                (string.copy (& error.detail)))))])]
    [(ErrImportRun message)
      (io.panic (& (str_cat.str-cat "import-plan: " message)))]))

;; Revalidate every seal of `profile` beneath the plan's bindings: empty
;; when admitted, else the rejection text.
(define (revalidated
  [plan : (& discovery_import.ImportPlan)]
  [profile : (& n.NativeToolchainProfile)]) : String
  (match (rv.revalidate
    (&
      (rv.ToolchainRootBindings
        rv.bindings-version
        (rv.copy-roots (& plan.roots))))
    (& (rv.profile-seals profile))
    false
    rv.max-total-bytes)
    [(rv.InventoryAdmitted _) ""]
    [(rv.InventoryRejected why) (rv.rejection-text (& why))]))

(define (search-roots-sealed [root : (& str)]) : unit
  (match (plan-with root (& arch-dirs) (& arch-dirs))
    [(ErrImportPlan message)
      (check! false (str_cat.str-cat "plan-import: " message))]
    [(OkImportPlan plan)
      (let
        [want : String " compiler-runtime: sysroot: sysroot:extra search-1:"]
        (check!
          (string.eq (& (rows-text (& plan.request.search-roots))) (& want))
          (str_cat.str-cat
            "in-root rows sit beneath the deepest root, out-of-root ones are pinned roots, duplicates drop:"
            (rows-text (& plan.request.search-roots))))
        (check!
          (and
            (empty? (& (array-ref plan.reasons 1)))
            (empty? (& (array-ref plan.reasons 2))))
          (str_cat.str-cat
            "both probed final links translate: "
            (string.copy (& (array-ref plan.reasons 1)))
            " / "
            (string.copy (& (array-ref plan.reasons 2)))))
        (check!
          (ends-with? (& (binding-host (& plan) "search-1")) "/opt/libs")
          "search-1 is bound to the out-of-root directory itself")
        (check!
          (any? [i (iterator.range 0 (array-length (& plan.request.roots)))]
            (and
              (string.eq (& (array-ref plan.request.roots i).id) "search-1")
              (match (array-ref plan.request.roots i).role
                [(t.LibrarySearchRoot) true]
                [_ false])))
          "an out-of-root directory has the library search root role")
        (let
          [profile : n.NativeToolchainProfile (pie-profile (& plan))]
          (check!
            (string.eq (& (rows-text (& profile.search-roots))) (& want))
            "the sealed PIE profile carries the ordered search roots")
          (check!
            (empty? (& (revalidated (& plan) (& profile))))
            (str_cat.str-cat
              "the unchanged tree revalidates: "
              (revalidated (& plan) (& profile))))
          ;; A search directory replaced by a symlink after import.
          (sh!
            (str_cat.str-cat
              "set -e; cd '"
              (string.copy root)
              "'; rmdir usr/lib/extra; ln -s ../../opt/libs usr/lib/extra"))
          (let
            [why : String (revalidated (& plan) (& profile))]
            (check!
              (and
                (string.contains (& why) "sysroot/extra")
                (or
                  (string.contains (& why) "escapes-root")
                  (string.contains (& why) "unexpected-node")))
              (str_cat.str-cat "a symlinked search directory is rejected: " why)))
          (check!
            (match (discovery_import.import-plan (& plan))
              [(ErrImportRun message)
                (string.contains (& message) "between discovery and import")]
              [_ false])
            "the importer's final observation rechecks the search directories")
          (sh!
            (str_cat.str-cat
              "set -e; cd '"
              (string.copy root)
              "'; rm usr/lib/extra; mkdir usr/lib/extra"))
          (check!
            (empty? (& (revalidated (& plan) (& profile))))
            "a restored search directory revalidates")
          ;; A pinned out-of-root search root removed after import.
          (sh!
            (str_cat.str-cat
              "set -e; cd '"
              (string.copy root)
              "'; rmdir opt/libs"))
          (let
            [why : String (revalidated (& plan) (& profile))]
            (check!
              (and
                (string.contains (& why) "search-1")
                (string.contains (& why) "root-unavailable"))
              (str_cat.str-cat "a removed pinned search root is rejected: " why)))
          (sh!
            (str_cat.str-cat
              "set -e; cd '"
              (string.copy root)
              "'; mkdir opt/libs"))))]))

(define (empty? [text : (& str)]) : bool
  (= (string.string-length text) 0))

(define (rejected-operands [root : (& str)]) : unit
  (let
    [relative : String
      (pie-reason
        root
        (& (str_cat.str-cat (string.copy (& arch-dirs)) " -Lrelative/lib")))]
    [file : String
      (pie-reason
        root
        (&
          (str_cat.str-cat
            (string.copy (& arch-dirs))
            " -L@ROOT@/usr/lib/libc.so.6")))]
    [missing : String
      (pie-reason
        root
        (&
          (str_cat.str-cat
            (string.copy (& arch-dirs))
            " -L@ROOT@/usr/lib/missing")))]
    [disagree : String
      (pie-reason
        root
        (&
          (str_cat.str-cat
            (string.copy (& arch-dirs))
            " -L@ROOT@/usr/lib/extra2")))]
    (check!
      (starts-with? (& relative) "relative -L directory: -Lrelative/lib")
      (str_cat.str-cat "a relative -L is a mode reason: " relative))
    (check!
      (starts-with? (& file) "-L is not a real directory: ")
      (str_cat.str-cat "a regular-file -L is a mode reason: " file))
    (check!
      (starts-with? (& missing) "-L is not a real directory: ")
      (str_cat.str-cat "a missing -L is a mode reason: " missing))
    (check!
      (string.eq
        (& disagree)
        "-L directories disagree with the other final links")
      (str_cat.str-cat "final links must agree on their -L list: " disagree))))

;; `rows` followed by `row`.
(define (appended
  [rows : (& r (__tl_dyn-array n.ProfileSearchRoot))]
  [row : n.ProfileSearchRoot]) : (__tl_dyn-array n.ProfileSearchRoot)
  (let
    [count : i64 (array-length rows)]
    [out : (__tl_dyn-array n.ProfileSearchRoot)
      (__tl_make-array n.ProfileSearchRoot (+ count 1))]
    (for [i (iterator.range 0 count)]
      (set! (array-ref out i) (clone.deep (array-ref (deref rows) i))))
    (set! (array-ref out count) row)
    out))

;; `request` with `rows` as its search roots.
(define (with-rows
  [request : (& r t.LinuxImportRequest)]
  [rows : (__tl_dyn-array n.ProfileSearchRoot)]) : t.LinuxImportRequest
  (let
    [out : t.LinuxImportRequest (clone.deep (deref request))]
    (set! out.search-roots rows)
    out))

;; Check that the explicit importer refuses `request` with a detail that
;; contains `want`.
(define (refused!
  [request : (& t.LinuxImportRequest)]
  [binding : (& t.LinuxImportBinding)]
  [want : (& str)]
  [label : (& str)]) : unit
  (let
    [got : String
      (match (linux_import.import-linux-profiles request binding)
        [(OkLinuxImport _) (string.copy "imported")]
        [(ErrLinuxImport error)
          (str_cat.str-cat
            (string.copy (& error.field))
            ": "
            (string.copy (& error.detail)))])]
    (check!
      (string.contains (& got) want)
      (str_cat.str-cat "the importer refuses " (string.copy label) ": " got))))

;; One bad request per search-row check, and a file placed in a library
;; search root: each is the valid plan's request with one change, imported
;; against that request's own observations.
(define (importer-refusals [root : (& str)]) : unit
  (match (plan-with root (& arch-dirs) (& arch-dirs))
    [(ErrImportPlan message)
      (check! false (str_cat.str-cat "plan-import: " message))]
    [(OkImportPlan plan)
      (match (linux_import.observe-linux-files (& plan.request) (& plan.roots))
        [(linux_import.LinuxObserveRejected why)
          (check!
            false
            (str_cat.str-cat "observe: " (rv.rejection-text (& why))))]
        [(linux_import.LinuxObserved binding)
          (let
            [request : (& plan t.LinuxImportRequest) (& plan.request)]
            [rows : (& plan (__tl_dyn-array n.ProfileSearchRoot))
              (& plan.request.search-roots)]
            (check!
              (match (linux_import.import-linux-profiles request (& binding))
                [(OkLinuxImport _) true]
                [_ false])
              "the unchanged request imports")
            (refused!
              (&
                (with-rows
                  request
                  (appended rows (n.ProfileSearchRoot "nowhere" ""))))
              (& binding)
              "search root names an undeclared root: nowhere"
              "an undeclared root")
            (refused!
              (&
                (with-rows
                  request
                  (appended rows (n.ProfileSearchRoot "sysroot" "extra/../lib"))))
              (& binding)
              "search root is not a normalized non-escaping relative path"
              "a non-normalized path")
            (refused!
              (&
                (with-rows
                  request
                  (appended rows (clone.deep (array-ref (deref rows) 0)))))
              (& binding)
              "search root is listed twice"
              "a duplicate row")
            (let
              [many : (__tl_dyn-array n.ProfileSearchRoot)
                (__tl_make-array n.ProfileSearchRoot 33)]
              (for [i (iterator.range 0 33)]
                (set!
                  (array-ref many i)
                  (n.ProfileSearchRoot
                    "sysroot"
                    (str_cat.str-cat "d" (string.int->string i)))))
              (refused!
                (& (with-rows request many))
                (& binding)
                "search roots exceed the import bound"
                "more than 32 rows"))
            (let
              [kept : (__tl_dyn-array n.ProfileSearchRoot)
                (__tl_make-array n.ProfileSearchRoot 0)]
              (for [i (iterator.range 0 (array-length rows))]
                (unless
                  (string.eq (& (array-ref (deref rows) i).root-id) "search-1")
                  (set!
                    kept
                    (appended (& kept) (clone.deep (array-ref (deref rows) i))))))
              (refused!
                (& (with-rows request kept))
                (& binding)
                "library search root names no search row: search-1"
                "a search-N root no row names"))
            (let
              [moved : t.LinuxImportRequest (clone.deep (deref request))]
              (set! (array-ref moved.files 0).root-id "search-1")
              (refused!
                (& moved)
                (& binding)
                "file lives in a root of the wrong role"
                "a file in a library search root")))])]))

(define (main) : i64
  ;; Beneath the working directory: discovery rejects temporary paths.
  (match (fs.try-create-temp-dir-in
    (& (fs.current-dir))
    "typelisp-toolchain-search-roots")
    [(OkIoString dir)
      (make-tree (& dir))
      (search-roots-sealed (& dir))
      (rejected-operands (& dir))
      (importer-refusals (& dir))
      (sh! (str_cat.str-cat "rm -rf -- '" (string.copy (& dir)) "'"))]
    [_ (check! false "cannot create the fixture directory")])
  (if (= failures 0)
    42
    1))