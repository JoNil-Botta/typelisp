(import cli_option_core as cli_option)

;; package_source_core.tl - Shared package source discovery helpers.
;;
;; Package-wide tool commands should agree on which files belong to a package.
;; This module resolves a `typelisp.pkg` path, loads the manifest, and walks the
;; package root for regular `.tl` files in deterministic order. Package-local
;; `tests` directories are reserved for `typelisp test` and fixture corpora, so
;; ordinary package source discovery skips them. Hosts without directory
;; enumeration fall back to the manifest entry source.
(import stdlib.arena)
(import stdlib.iterator)
(import source_text_core as source_text)
(import compiler_owned_view as owned_view)
(import package_cache_inventory as cache_inventory)
(import stdlib.fs)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import stdlib.sort)
(import (sort.vec String) as name_sort)
(import compiler_ast_types as ast)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_load)
(import compiler_diagnostic as cdiag)
(import tlci_core as tlci)
(import package_lock_core)

(defstruct PackageSourceSet
  (manifest-path String)
  (manifest-dir String)
  (manifest compiler_load.CompilerPkgManifest)
  (sources svec.Vec))

(defenum ResultPackageSourceSet
  (:must-use)
  (Ok PackageSourceSet)
  (Err String))

(defenum PackageSourceFailure
  (ManifestFailure (Box cdiag.CompilerDiagnostic))
  (DiscoveryFailure String))

(defenum ResultPackageSourceSetDiagnostic
  (:must-use)
  (Ok PackageSourceSet)
  (Err PackageSourceFailure))

(define (package-source-render-failure [failure : PackageSourceFailure])
  (:cold) : String
  (match failure
    [(ManifestFailure diag)
      (str_cat.str-cat
        "invalid package manifest: "
        (compiler_load.compiler-load-render-manifest-diagnostic (deref diag)))]
    [(DiscoveryFailure message) message]))

(define (package-source-render-tool-failure [failure : PackageSourceFailure])
  (:cold) : String
  (match failure
    [(DiscoveryFailure message)
      (cdiag.compiler-diagnostic-tool-message (ToolDiscovery) message)]
    [(ManifestFailure diag)
      (package-source-render-failure (ManifestFailure diag))]))

(defenum ResultPackageSourceList
  (:must-use)
  (Ok svec.Vec)
  (Err String))

;; A fetched checkout is an authority boundary, not merely a lexical prefix.
;; Callers must validate a package-controlled path without following symbolic
;; links or Windows reparse points before any later API is allowed to open it.
(defenum ResultPackageSourceConfinedPath
  (:must-use)
  (Ok String)
  (Err String))

(defenum PackageSourceConfinedPathKind
  (File)
  (Directory)
  (Any))

(defenum ResultPackageSourceDigest
  (:must-use)
  (Ok i64)
  (Err String))

(defenum PackageSourceDigestFailure
  (InvalidSourceSet String)
  (SourceReadFailure String String))

(defenum ResultPackageSourceDigestDiagnostic
  (:must-use)
  (Ok i64)
  (Err PackageSourceDigestFailure))

(define (package-source-render-digest-failure
  [failure : PackageSourceDigestFailure])
  (:cold) : String
  (match failure
    [(or (InvalidSourceSet message) (SourceReadFailure _ message)) message]))

(defenum PackageSourceBindingVerification
  (:must-use)
  (Match i64)
  ;; Stable ordering: expected/current-source digest first, actual/image
  ;; digest second.
  (Mismatch i64 i64)
  (Unreadable String)
  (MissingOrLegacy)
  (UnsupportedSchema i64)
  (Malformed String))

(define (package-source-char-code-at [text : (& text str)] [idx : i64])
  (:cold) : i64
  (cast (string.string-ref text idx) : i64))

(define (package-source-string-less? [left : String] [right : String])
  (:cold) : bool
  (let
    [left-len : i64 (string.string-length left)]
    [right-len : i64 (string.string-length right)]
    [limit : i64
      (if (< left-len right-len)
        left-len
        right-len)]
    [idx : i64 0]
    [done : bool false]
    [less : bool false]
    (while (and (not done) (< idx limit))
      (let
        [lc : i64 (package-source-char-code-at left idx)]
        [rc : i64 (package-source-char-code-at right idx)]
        (if (= lc rc)
          (+= idx 1)
          (begin
            (set! less (< lc rc))
            (set! done true)))))
    (if done
      less
      (< left-len right-len))))

(define (package-source-vec-insert-slot-from
  [items : (& items svec.Vec)]
  [value : String]
  [index : i64])
  (:cold) : i64
  (if (>= index (svec.len (& items)))
    index
    (let
      [head : String (svec.get (& items) index "")]
      (if (string.eq head value)
        -1
        (if (package-source-string-less?
          (owned_view.compiler-owned-shared-view value)
          head)
          index
          (package-source-vec-insert-slot-from items value (+ index 1)))))))

(define (package-source-vec-copy-range
  [items : (& items svec.Vec)]
  [out : svec.Vec]
  [start : i64]
  [end : i64])
  (:cold) : svec.Vec
  (let
    [cur : svec.Vec out]
    (for [idx (iterator.range start end)]
      (svec.push-ref! (&mut cur) (svec.get (& items) idx "")))
    cur))

(define (package-source-vec-insert-at
  [items : svec.Vec]
  [value : String]
  [slot : i64])
  (:cold) : svec.Vec
  (let
    [out : svec.Vec (svec.with-capacity (+ (svec.len (& items)) 1))]
    (set! out (package-source-vec-copy-range items out 0 slot))
    (svec.push-ref! (&mut out) value)
    (set!
      out
      (package-source-vec-copy-range items out slot (svec.len (& items))))
    out))

(define (package-source-vec-insert [items : svec.Vec] [value : String])
  (:cold) : svec.Vec
  (let
    [slot : i64
      (package-source-vec-insert-slot-from
        items
        (owned_view.compiler-owned-shared-view value)
        0)]
    (if (< slot 0)
      items
      (package-source-vec-insert-at items value slot))))

(define (package-source-manifest-dir [manifest-path : String])
  (:cold) : String
  (let
    [dir : String (compiler_load.compiler-load-dirname manifest-path)]
    (if (= (string.string-length dir) 0)
      "."
      dir)))

(define (package-source-load-manifest [path : String])
  (:cold) : ResultPackageSourceSetDiagnostic
  (let
    [input : compiler_load.CompilerPackageManifestInput
      (compiler_load.compiler-load-capture-manifest-input (& path) "")]
    (match input.value
      [(Rejected _ diag _ _) (Err (ManifestFailure diag))]
      [(Admitted manifest)
        (Ok
          (PackageSourceSet
            (string.copy (& path))
            (package-source-manifest-dir path)
            manifest
            (svec.new)))])))

(define (package-source-resolve-manifest
  [command : String]
  [manifest-path : String]
  [has-manifest : bool])
  (:cold) : ResultPackageSourceSetDiagnostic
  (let
    [resolved : compiler_load.CompilerLoadMaybePath
      (compiler_load.compiler-load-select-manifest-path
        manifest-path
        has-manifest)]
    (match resolved
      [(CompilerLoadNoPath)
        (Err
          (DiscoveryFailure
            (str_cat.str-cat
              command
              ": could not find typelisp.pkg from '.' or any parent directory")))]
      [(CompilerLoadSomePath path) (package-source-load-manifest path)])))

(define (package-source-relative-join
  [prefix : (& prefix str)]
  [name : (& name str)])
  (:cold) : String
  (if (= (string.string-length prefix) 0)
    (string.copy name)
    (compiler_load.compiler-load-join-root-path
      (string.copy prefix)
      (string.copy name))))

(define (package-source-root-join
  [root : (& root str)]
  [relative : (& relative str)])
  (:cold) : String
  (if (= (string.string-length relative) 0)
    (string.copy root)
    (compiler_load.compiler-load-join-root-path
      (string.copy root)
      (string.copy relative))))

(define (package-source-fetched-boundary-message
  [package-name : String]
  [field : String]
  [requested : String]
  [checkout-root : String])
  (:cold) : String
  (str_cat.str-cat
    "build: fetched package `"
    package-name
    "` field `"
    field
    "` path `"
    requested
    "` is not confined to locked checkout `"
    checkout-root
    "`"))

(define (package-source-confined-kind-ok?
  [kind : fs.FsFileKind]
  [expected : PackageSourceConfinedPathKind])
  (:cold) : bool
  (match expected
    [(File) (fs.file-kind-regular? kind)]
    [(Directory) (fs.file-kind-directory? kind)]
    [(Any) (or (fs.file-kind-regular? kind) (fs.file-kind-directory? kind))]))

(define (package-source-confined-existing-path-from
  [package-name : String]
  [field : String]
  [requested : String]
  [checkout-root : String]
  [normalized : (& normalized str)]
  [cursor : i64]
  [prefix : String]
  [expected : PackageSourceConfinedPathKind])
  (:cold) : ResultPackageSourceConfinedPath
  (let
    [n : i64 (string.string-length normalized)]
    [separator : i64 (package-source-relative-separator normalized cursor n)]
    [segment : String (string.substring normalized cursor (- separator cursor))]
    [next-prefix : String (package-source-relative-join prefix segment)]
    [candidate : String (package-source-root-join checkout-root next-prefix)]
    [last : bool (>= separator n)]
    (match (fs.try-file-kind-no-follow (& candidate))
      [(ErrFsFileKind _)
        (Err
          (package-source-fetched-boundary-message
            package-name
            field
            requested
            checkout-root))]
      [(OkFsFileKind kind)
        (if (if last
          (package-source-confined-kind-ok? kind expected)
          (fs.file-kind-directory? kind))
          (if last
            (Ok candidate)
            (package-source-confined-existing-path-from
              package-name
              field
              requested
              checkout-root
              normalized
              (+ separator 1)
              next-prefix
              expected))
          (Err
            (package-source-fetched-boundary-message
              package-name
              field
              requested
              checkout-root)))])))

;; Resolve one package-controlled suffix below a fetched checkout. Every path
;; segment must already exist and be an ordinary directory or regular file;
;; links/reparse points and missing components fail with the same deterministic
;; boundary diagnostic, so an outside target is never probed.
(define (package-source-confined-existing-path
  [package-name : String]
  [field : String]
  [requested : String]
  [checkout-root : String]
  [expected : PackageSourceConfinedPathKind])
  (:cold) : ResultPackageSourceConfinedPath
  (let
    [normalized-root : String
      (compiler_load.compiler-load-normalize-path checkout-root)]
    [normalized-request : String (fs.path-normalize (& requested))]
    (if (not (fs.path-safe-relative? (& requested)))
      (Err
        (package-source-fetched-boundary-message
          package-name
          field
          requested
          normalized-root))
      (match (fs.try-file-kind-no-follow (& normalized-root))
        [(ErrFsFileKind _)
          (Err
            (package-source-fetched-boundary-message
              package-name
              field
              requested
              normalized-root))]
        [(OkFsFileKind root-kind)
          (if (fs.file-kind-directory? root-kind)
            (package-source-confined-existing-path-from
              package-name
              field
              requested
              normalized-root
              normalized-request
              0
              ""
              expected)
            (Err
              (package-source-fetched-boundary-message
                package-name
                field
                requested
                normalized-root)))]))))

(define (package-source-confined-existing-file
  [package-name : String]
  [field : String]
  [requested : String]
  [checkout-root : String])
  (:cold) : ResultPackageSourceConfinedPath
  (package-source-confined-existing-path
    package-name
    field
    requested
    checkout-root
    (File)))

(define (package-source-fetched-checkout-audit-error
  [package-name : String]
  [checkout-root : String]
  [relative : (& str)])
  (:cold) : ResultPackageSourceConfinedPath
  (Err
    (package-source-fetched-boundary-message
      package-name
      "checkout path"
      (if (string.eq relative "")
        "."
        (string.copy relative))
      checkout-root)))

;; Match every segment to the on-disk spelling verified by the inventory.
(define (package-source-fetched-directory-spelling?
  [dir : (& str)]
  [relative : (& relative str)])
  (:cold) : bool
  (let
    [size : i64 (string.string-length relative)]
    [end : i64 (package-source-relative-separator relative 0 size)]
    [segment : (& relative str) (string.substring-view relative 0 end)]
    (match (fs.try-read-dir dir)
      [(OkIoStringVector listing)
        (for [i (iterator.range 0 (fs.string-vector-len (& listing)))]
          (let
            [name : String (fs.string-vector-get (& listing) i "")]
            (when
              (string.eq (& name) segment)
              (return
                (or
                  (= end size)
                  (package-source-fetched-directory-spelling?
                    (& (fs.path-join dir segment))
                    (string.substring-view
                      relative
                      (+ end 1)
                      (- size (+ end 1)))))))))
        false]
      [_ false])))

(define (package-source-fetched-checkout-audit-entry
  [package-name : String]
  [checkout-root : String]
  [relative : (& relative str)]
  [name : String])
  (:cold) : ResultPackageSourceConfinedPath
  ;; The checkout implementation owns the root `.git` directory, and the
  ;; compiler owns the root `target/` build tree that concurrent builds of this
  ;; package rewrite while the audit runs. Neither is walked: an entry there is
  ;; confined on its own, tracked sources are read against their inventory
  ;; blob IDs, and native search paths may not name `target/`. A nested `.git`
  ;; or `target` remains subject to the audit.
  (if (and
    (string.eq relative "")
    (or
      (string.eq name ".git")
      (cache_inventory.package-inventory-build-output? (& name))))
    (Ok checkout-root)
    (let
      [child-relative : String (package-source-relative-join relative name)]
      [child : String (package-source-root-join checkout-root child-relative)]
      (match (fs.try-file-kind-no-follow (& child))
        [(ErrFsFileKind _)
          (package-source-fetched-checkout-audit-error
            package-name
            checkout-root
            (& child-relative))]
        [(OkFsFileKind kind)
          (if (fs.file-kind-directory? kind)
            (package-source-fetched-checkout-audit-dir
              package-name
              checkout-root
              child-relative)
            (if (fs.file-kind-regular? kind)
              (Ok child)
              (Err
                (package-source-fetched-boundary-message
                  package-name
                  "checkout path"
                  child-relative
                  checkout-root))))]))))

(define (package-source-fetched-checkout-audit-entries-from
  [package-name : String]
  [checkout-root : String]
  [relative : (& relative str)]
  [entries : svec.Vec])
  (:cold) : ResultPackageSourceConfinedPath
  (for [index (iterator.range 0 (svec.len (& entries)))]
    (let
      [_
        (try
          (package-source-fetched-checkout-audit-entry
            (owned_view.compiler-owned-shared-view package-name)
            (owned_view.compiler-owned-shared-view checkout-root)
            relative
            (svec.get (& entries) index "")))]
      unit))
  (Ok checkout-root))

(define (package-source-fetched-checkout-audit-dir
  [package-name : String]
  [checkout-root : String]
  [relative : String])
  (:cold) : ResultPackageSourceConfinedPath
  (let
    [dir : String (package-source-root-join checkout-root relative)]
    (match (fs.try-read-dir (& dir))
      [(ErrIoStringVector _)
        (package-source-fetched-checkout-audit-error
          package-name
          checkout-root
          (& relative))]
      [(OkIoStringVector entries)
        (package-source-fetched-checkout-audit-entries-from
          package-name
          checkout-root
          relative
          (package-source-sort-entries (& entries)))])))

;; Refuse any package-controlled symbolic link, junction, reparse point, or
;; other special filesystem object before graph loading starts. This is a
;; conservative physical-containment proof: ordinary in-checkout layouts and
;; normalized `..` segments remain valid, while links are never followed.
(define (package-source-fetched-checkout-audit
  [package-name : String]
  [checkout-root : String])
  (:cold) : ResultPackageSourceConfinedPath
  (let
    [normalized-root : String
      (compiler_load.compiler-load-normalize-path checkout-root)]
    (match (fs.try-file-kind-no-follow (& normalized-root))
      [(ErrFsFileKind _)
        (Err
          (package-source-fetched-boundary-message
            package-name
            "checkout root"
            "."
            normalized-root))]
      [(OkFsFileKind kind)
        (if (fs.file-kind-directory? kind)
          (package-source-fetched-checkout-audit-dir
            package-name
            normalized-root
            "")
          (Err
            (package-source-fetched-boundary-message
              package-name
              "checkout root"
              "."
              normalized-root)))])))

(define (package-source-internal-dir? [name : (& name str)])
  (:cold) : bool
  (or
    (string.eq name "target")
    (string.eq name ".git")
    (string.eq name ".hg")
    (string.eq name ".svn")
    (string.eq name ".jj")))

(define (package-source-test-dir? [name : (& str)])
  (:cold) : bool
  (string.eq name "tests"))

(define (package-source-skip-dir? [name : (& str)] [at-root : bool])
  (:cold) : bool
  (or
    (package-source-internal-dir? name)
    (package-source-test-dir? name)
    (and at-root (string.eq name (package_lock_core.package-edit-area-name)))))

(define (package-source-sorted-names
  [entries : (& fs.FsStringVector)]
  [excluded : (& (Slice String))])
  (:cold) : svec.Vec
  (let
    [kept : svec.Vec (svec.with-capacity (fs.string-vector-len entries))]
    (for [index (iterator.range 0 (fs.string-vector-len entries))]
      (let
        [name : String (fs.string-vector-get entries index "")]
        (unless
          (any? [skip excluded]
            (string.eq (& name) skip))
          (svec.push-ref! (&mut kept) name))))
    (name_sort.sort! (&mut kept) sort.string-less?)
    kept))

;; The sort clones every name it compares, so it runs in its own arena and
;; only the sorted rows are copied out.
(define (package-source-sort-entries-excluding
  [entries : (& fs.FsStringVector)]
  [excluded : (& (Slice String))])
  (:cold) : svec.Vec
  (let
    [scratch : arena.Arena (arena.make)]
    [sorted : svec.Vec
      (in-arena scratch (package-source-sorted-names entries excluded))]
    [out : svec.Vec (svec.with-capacity (svec.len (& sorted)))]
    (for [index (iterator.range 0 (svec.len (& sorted)))]
      (svec.push-ref! (&mut out) (svec.get (& sorted) index "")))
    (arena.destroy-safe! scratch)
    out))

;; Directory names are unique, so sorting alone makes the order canonical.
(define (package-source-sort-entries [entries : (& fs.FsStringVector)])
  (:cold) : svec.Vec
  (let
    [excluded : (Array String 0) (make-array String 0)]
    (package-source-sort-entries-excluding entries (& excluded))))

(define (package-source-dir-has-manifest? [dir : String])
  (:cold) : bool
  (compiler_load.compiler-load-manifest-present?
    (& (compiler_load.compiler-load-join-root-path dir "typelisp.pkg"))))

(define (package-source-tl-file? [path : (& path str)])
  (:cold) : bool
  (string.eq (fs.extension path) "tl"))

(define (package-source-include-kind?
  [path : (& path str)]
  [kind : fs.FsFileKind])
  (:cold) : bool
  (and (fs.file-kind-regular? kind) (package-source-tl-file? path)))

(define (package-source-entry-error
  [command : String]
  [path : String]
  [error : io.IoError])
  (:cold) : ResultPackageSourceList
  (Err
    (str_cat.str-cat
      command
      ": failed to inspect package path '"
      path
      "': "
      (io.error-message error))))

(define (package-source-read-dir-error
  [command : String]
  [path : String]
  [error : io.IoError])
  (:cold) : ResultPackageSourceList
  (Err
    (str_cat.str-cat
      command
      ": failed to read package directory '"
      path
      "': "
      (io.error-message error))))

(define (package-source-entry-list [root : (& str)] [entry-path : (& str)])
  (:cold) : svec.Vec
  (let
    [entry : String
      (compiler_load.compiler-load-normalize-path
        (package-source-root-join root (string.copy entry-path)))]
    [items : svec.Vec (svec.new)]
    (svec.push-ref! (&mut items) entry)
    items))

(define (package-source-scan-dir
  [command : String]
  [root : (& root str)]
  [relative : String]
  [acc : svec.Vec])
  (:cold) : ResultPackageSourceList
  (let
    [dir : String (package-source-root-join root relative)]
    (match (fs.try-read-dir (& dir))
      [(ErrIoStringVector error)
        (package-source-read-dir-error command dir error)]
      [(OkIoStringVector entries)
        (if (and
          (source_text.starts-with? (& relative) "tests/")
          (fs.string-vector-contains? (& entries) ".typelisp-test-fixture"))
          (Ok acc)
          (package-source-scan-entries
            command
            root
            relative
            (package-source-sort-entries (& entries))
            acc))])))

(define (package-source-scan-optional-dir-excluding
  [command : String]
  [root : String]
  [relative : String]
  [acc : svec.Vec]
  [excluded : (& excluded (Slice String))])
  (:cold) : ResultPackageSourceList
  (let
    [dir : String (package-source-root-join root relative)]
    (match (fs.try-read-dir (& dir))
      [(ErrIoStringVector error)
        (if (or
          (io.error-not-found? (owned_view.compiler-owned-shared-view error))
          (io.error-unsupported? (owned_view.compiler-owned-shared-view error)))
          (Ok acc)
          (package-source-read-dir-error command dir error))]
      [(OkIoStringVector entries)
        (package-source-scan-entries
          command
          root
          relative
          (package-source-sort-entries-excluding (& entries) excluded)
          acc)])))

(define (package-source-scan-optional-dir
  [command : String]
  [root : String]
  [relative : String]
  [acc : svec.Vec])
  (:cold) : ResultPackageSourceList
  (let
    [excluded : (Array String 0) (make-array String 0)]
    (package-source-scan-optional-dir-excluding
      command
      root
      relative
      acc
      (& excluded))))

(define (package-source-scan-root
  [command : String]
  [root : (& str)]
  [entry-path : (& str)])
  (:cold) : ResultPackageSourceList
  (match (fs.try-read-dir root)
    [(ErrIoStringVector error)
      (if (io.error-unsupported? (owned_view.compiler-owned-shared-view error))
        (Ok (package-source-entry-list root entry-path))
        (package-source-read-dir-error command (string.copy root) error))]
    [(OkIoStringVector entries)
      (package-source-scan-entries
        command
        root
        ""
        (package-source-sort-entries (& entries))
        (svec.new))]))

;; Classify one listed entry from its no-follow inspection. The listing and
;; the inspection are separate syscalls, so another process may remove the
;; entry in between (a concurrent lock writer renames its stage sibling away):
;; not-found means "vanished since listing" and contributes nothing. Every
;; other inspection failure stays fatal. A source file that vanishes after it
;; was selected still fails when it is read.
(define (package-source-scan-kind
  [command : String]
  [root : (& root str)]
  [child-relative : String]
  [child-path : String]
  [inspected : fs.ResultFsFileKind]
  [acc : svec.Vec])
  (:cold) : ResultPackageSourceList
  (match inspected
    [(ErrFsFileKind error)
      (if (io.error-not-found? (owned_view.compiler-owned-shared-view error))
        (Ok acc)
        (package-source-entry-error command child-path error))]
    [(OkFsFileKind kind)
      (if (fs.file-kind-directory? kind)
        (if (package-source-dir-has-manifest? child-path)
          (Ok acc)
          (package-source-scan-dir command root child-relative acc))
        (if (package-source-include-kind? child-path kind)
          (Ok
            (package-source-vec-insert
              acc
              (compiler_load.compiler-load-normalize-path child-path)))
          (Ok acc)))]))

;; Names are classified before any inspection: skipped directories and lock
;; stage siblings (at any depth, whatever their kind) are never inspected.
(define (package-source-scan-one
  [command : String]
  [root : (& root str)]
  [relative : (& relative str)]
  [name : String]
  [acc : svec.Vec])
  (:cold) : ResultPackageSourceList
  (if (or
    (package-source-skip-dir? (& name) (string.eq relative ""))
    (package_lock_core.package-lock-stage-name? (& name)))
    (Ok acc)
    (let
      [child-relative : String (package-source-relative-join relative name)]
      [child-path : String (package-source-root-join root child-relative)]
      ;; Do not follow symbolic links or Windows reparse points. Package and
      ;; workspace discovery must stay inside the lexical root and a directory
      ;; link back to an ancestor must not turn traversal into a cycle.
      [inspected : fs.ResultFsFileKind
        (fs.try-file-kind-no-follow (& child-path))]
      (package-source-scan-kind
        command
        root
        child-relative
        child-path
        inspected
        acc))))

(define (package-source-scan-entries-from
  [command : String]
  [root : (& root str)]
  [relative : (& relative str)]
  [entries : svec.Vec]
  [index : i64]
  [acc : svec.Vec])
  (:cold) : ResultPackageSourceList
  (if (>= index (svec.len (& entries)))
    (Ok acc)
    (let
      [next
        (try
          (package-source-scan-one
            (owned_view.compiler-owned-shared-view command)
            root
            relative
            (svec.get (& entries) index "")
            acc))]
      (package-source-scan-entries-from
        command
        root
        relative
        entries
        (+ index 1)
        next))))

(define (package-source-scan-entries
  [command : String]
  [root : (& root str)]
  [relative : String]
  [entries : svec.Vec]
  [acc : svec.Vec])
  (:cold) : ResultPackageSourceList
  (package-source-scan-entries-from command root relative entries 0 acc))

;; Discover ordinary package-style TypeLisp sources below an explicit root.
;; Unlike `package-source-discover-for`, this does not require or parse a
;; manifest at the root. It exists for tooling such as the LSP workspace index
;; that receives roots from its protocol while still needing exactly the same
;; deterministic traversal, exclusion, regular-file, and nested-package rules.
(define (package-source-discover-root-for
  [command : String]
  [root : (& root str)])
  (:cold) : ResultPackageSourceList
  (let
    [normalized-root : String (compiler_load.compiler-load-normalize-path root)]
    (match (fs.try-read-dir (& normalized-root))
      [(ErrIoStringVector error)
        (package-source-read-dir-error command normalized-root error)]
      [(OkIoStringVector entries)
        (package-source-scan-entries
          command
          normalized-root
          ""
          (package-source-sort-entries (& entries))
          (svec.new))])))

;; Return the next normalized path-separator position, or `end`.
(define (package-source-relative-separator
  [relative : (& relative str)]
  [start : i64]
  [end : i64])
  (:cold) : i64
  (let
    [index : i64 start]
    (while (and
      (< index end)
      (not (fs.path-separator? (string.string-ref relative index))))
      (+= index 1))
    index))

;; Check the directory segments that lead to one source. The root's own
;; manifest is allowed; a manifest below it is a nested-package boundary.
(define (package-source-relative-parent-eligible?
  [root : (& root str)]
  [relative : (& relative str)]
  [discover : bool])
  (:cold) : bool
  (let
    [end : i64 (fs.last-separator-index relative)]
    [cursor : i64 0]
    [prefix : String ""]
    [eligible : bool true]
    (while (and eligible (>= end 0) (< cursor end))
      (let
        [separator : i64
          (package-source-relative-separator relative cursor end)]
        [name : String (string.substring relative cursor (- separator cursor))]
        (if (or
          (= (string.string-length name) 0)
          (and discover (package-source-skip-dir? (& name) (= cursor 0))))
          (set! eligible false)
          (let
            [next-prefix : String (package-source-relative-join prefix name)]
            [parent : String (package-source-root-join root next-prefix)]
            (set! prefix next-prefix)
            (set!
              eligible
              (and
                (or
                  (not discover)
                  (match (fs.try-file-kind-no-follow (& parent))
                    [(ErrFsFileKind _) false]
                    [(OkFsFileKind kind) (fs.file-kind-directory? kind)]))
                (not (package-source-dir-has-manifest? parent))))))
        (set! cursor (+ separator 1))))
    eligible))

;; Parent-policy half of the single-path check. This intentionally does not
;; require the file itself to exist so an unsaved open document can still be
;; associated with its workspace root.
(define (package-source-path-location-eligible-for-root?
  [root : (& root str)]
  [path : (& path str)])
  (:cold) : bool
  (let
    [normalized-root : String (compiler_load.compiler-load-normalize-path root)]
    [normalized-path : String (compiler_load.compiler-load-normalize-path path)]
    [relative : String
      (compiler_load.compiler-load-root-relative-path
        normalized-root
        normalized-path)]
    (and
      (not (string.eq relative normalized-path))
      (fs.path-safe-relative? (& relative))
      (package-source-tl-file? normalized-path)
      (package-source-relative-parent-eligible? normalized-root relative true))))

;; Fast single-path counterpart to root discovery for file-watcher events.
;; The path must additionally be a current regular file.
(define (package-source-path-eligible-for-root?
  [root : (& root str)]
  [path : (& path str)])
  (:cold) : bool
  (let
    [normalized-path : String (compiler_load.compiler-load-normalize-path path)]
    (and
      (package-source-path-location-eligible-for-root? root normalized-path)
      (match (fs.try-file-kind-no-follow (& normalized-path))
        [(OkFsFileKind kind)
          (package-source-include-kind? normalized-path kind)]
        [(ErrFsFileKind _) false]))))

;; The loader's paths are relative to the working directory or already
;; absolute. Use absolute paths for ownership checks, and retain the loader's
;; spelling for the later source checks and their diagnostics.
(define (package-source-absolute-path [cwd : (& str)] [path : (& str)])
  (:cold) : String
  (compiler_load.compiler-load-normalize-path
    (if (compiler_load.compiler-load-absolute-path? path)
      (string.copy path)
      (package-source-root-join cwd path))))

(define (package-source-reachable-owned-files
  [paths : (& ast.AstDeclPathList)]
  [manifest-dir : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [invocation : (& cli_option.CompilerInvocationPaths)])
  (:cold) : svec.Vec
  (let
    [cwd : String (fs.current-dir)]
    [root : String (package-source-absolute-path (& cwd) manifest-dir)]
    [stdlib-dir : String (package-source-root-join (& root) "stdlib")]
    [last-path : String ""]
    [sources : svec.Vec (svec.new)]
    (for [index (iterator.range 0 (ast.ast-decl-path-list-len paths))]
      (let
        [path : String (ast.ast-decl-path-list-get paths index "")]
        (unless
          (string.eq path last-path)
          (let
            [absolute : String (package-source-absolute-path (& cwd) (& path))]
            [relative : String
              (compiler_load.compiler-load-root-relative-path
                (& root)
                (& absolute))]
            (when
              (and
                (not (string.eq relative absolute))
                (fs.path-safe-relative? (& relative))
                (not (compiler_load.compiler-load-stdlib-import? path))
                (not
                  (compiler_load.compiler-load-path-under-root?
                    (& absolute)
                    (& stdlib-dir)))
                (not
                  (compiler_load.compiler-load-stdlib-import?
                    (compiler_load.compiler-load-stdlib-owned-path-from-roots
                      (string.copy (& path))
                      stdlib-roots)))
                (package-source-relative-parent-eligible?
                  (& root)
                  (& relative)
                  false)
                ;; Compiled surfaces may contribute virtual labels. For a
                ;; fetched source, the snapshot identifies files even if a
                ;; tracked file disappeared after the load.
                (package-source-tl-file? (& absolute))
                (match (compiler_load.compiler-load-fetched-source
                  invocation
                  (& absolute))
                  [(Tracked _) true]
                  [(Untracked) false]
                  [(OutsideCheckout)
                    (match (fs.try-file-kind (& absolute))
                      [(OkFsFileKind kind) (fs.file-kind-regular? kind)]
                      [(ErrFsFileKind _) false])]))
              (set!
                sources
                (package-source-vec-insert sources (string.copy (& path)))))
            (set! last-path path)))))
    sources))

(define (package-source-scan-manifest-for
  [command : String]
  [manifest-path : (& str)]
  [manifest-dir : (& str)]
  [entry-path : (& str)]) : ResultPackageSourceList
  (let
    [root : String
      (if (string.eq manifest-dir "")
        "."
        (string.copy manifest-dir))]
    [sources
      (try
        (package-source-scan-root (string.copy (& command)) (& root) entry-path))]
    (if (= (svec.len (& sources)) 0)
      (Err
        (str_cat.str-cat
          command
          ": no TypeLisp source files found in package '"
          (string.copy manifest-path)
          "'"))
      (Ok sources))))

(define (package-source-discover-diagnostic-for
  [command : String]
  [manifest-path : String]
  [has-manifest : bool])
  (:cold) : ResultPackageSourceSetDiagnostic
  (let
    [base
      (try
        (package-source-resolve-manifest
          (owned_view.compiler-owned-shared-view command)
          manifest-path
          has-manifest))]
    [sources
      (match (package-source-scan-manifest-for
        command
        (& base.manifest-path)
        (& base.manifest-dir)
        (& base.manifest.entry))
        [(Ok sources) sources]
        [(Err message) (return (Err (DiscoveryFailure message)))])]
    (Ok
      (PackageSourceSet
        base.manifest-path
        base.manifest-dir
        base.manifest
        sources))))

(define (package-source-discover-for
  [command : String]
  [manifest-path : String]
  [has-manifest : bool])
  (:cold) : ResultPackageSourceSet
  (match (package-source-discover-diagnostic-for
    command
    manifest-path
    has-manifest)
    [(Ok sources) (Ok sources)]
    [(Err failure) (Err (package-source-render-failure failure))]))

;; Source-set provenance transcript -------------------------------------------------
;;
;; The transcript is framed with little-endian u64 lengths so concatenation
;; shapes cannot collide.  Files are read as bytes through `io.try-read-file`;
;; no text conversion or newline normalization is involved.
(define package-source-binding-domain : String
  "typelisp-package-source-set")
(define package-source-binding-schema-version : i64
  1)
(define package-source-binding-hash-modulus : i64
  2147483647)
(define package-source-binding-hash-multiplier : i64
  131)

(define (package-source-binding-hash-byte [hash : i64] [value : i64])
  (:cold) : i64
  (%
    (+ (* hash package-source-binding-hash-multiplier) (bit-and value 0xff))
    package-source-binding-hash-modulus))

(define (package-source-binding-hash-u64 [hash : i64] [value : i64])
  (:cold) : i64
  (let
    [next : i64 hash]
    (for [index (iterator.range 0 8)]
      (set!
        next
        (package-source-binding-hash-byte next (shr value (* index 8)))))
    next))

(define (package-source-binding-hash-string [hash : i64] [text : String])
  (:cold) : i64
  (let
    [next : i64 hash]
    [count : i64 (string.string-length text)]
    (for [index (iterator.range 0 count)]
      (set!
        next
        (package-source-binding-hash-byte
          next
          (cast (string.string-ref text index) : i64))))
    next))

(define (package-source-binding-hash-bytes
  [hash : i64]
  [bytes : (__tl_dyn-array u8)])
  (:cold) : i64
  (let
    [next : i64 hash]
    [count : i64 (array-length bytes)]
    (for [index (iterator.range 0 count)]
      (set!
        next
        (package-source-binding-hash-byte
          next
          (cast (array-ref bytes index) : i64))))
    next))

(define (package-source-binding-relative-path
  [root : (& root str)]
  [path : (& path str)])
  (:cold) : String
  (let
    [normalized-root : String (compiler_load.compiler-load-normalize-path root)]
    [normalized-path : String (compiler_load.compiler-load-normalize-path path)]
    [relative : String
      (if (= normalized-root ".")
        (owned_view.compiler-owned-shared-view normalized-path)
        (compiler_load.compiler-load-root-relative-path
          normalized-root
          normalized-path))]
    (if (and
      (> (string.string-length relative) 0)
      (not (string.eq relative "."))
      (fs.path-safe-relative? (& relative))
      (package-source-tl-file? relative)
      (not (string.eq relative normalized-path)))
      relative
      ;; A root of `.` has no lexical prefix after normalization; its
      ;; normalized path is nevertheless a valid package-relative spelling.
      (if (and
        (string.eq normalized-root ".")
        (> (string.string-length normalized-path) 0)
        (not (string.eq normalized-path "."))
        (fs.path-safe-relative? (& normalized-path))
        (package-source-tl-file? normalized-path))
        normalized-path
        ""))))

(define (package-source-binding-invalid-set-error
  [manifest-path : (& str)]
  [path : String]
  [reason : String])
  (:cold) : String
  (str_cat.str-cat
    "package '"
    (string.copy manifest-path)
    "' source '"
    path
    "': "
    reason))

(define (package-source-binding-read-error
  [manifest-path : (& str)]
  [path : String]
  [error : io.IoError])
  (:cold) : String
  (package-source-binding-invalid-set-error
    manifest-path
    path
    (str_cat.str-cat "unreadable source: " (io.error-message error))))

;; Hash one already-read source after its relative path and file length.  This
;; small helper keeps the main walker readable and makes the exact framing
;; explicit in one place.
(define (package-source-binding-hash-source
  [hash : i64]
  [relative : String]
  [bytes : (__tl_dyn-array u8)])
  (:cold) : i64
  (let
    [with-path-len : i64
      (package-source-binding-hash-u64 hash (string.string-length relative))]
    [with-path : i64
      (package-source-binding-hash-string with-path-len relative)]
    [with-file-len : i64
      (package-source-binding-hash-u64 with-path (array-length bytes))]
    (package-source-binding-hash-bytes with-file-len bytes)))

(define (package-source-set-digest [source-set : PackageSourceSet])
  (:cold) : ResultPackageSourceDigest
  (match (package-source-set-digest-diagnostic source-set)
    [(Ok digest) (Ok digest)]
    [(Err failure) (Err (package-source-render-digest-failure failure))]))

(define (package-source-set-digest-diagnostic [source-set : PackageSourceSet])
  (:cold) : ResultPackageSourceDigestDiagnostic
  (package-source-files-digest
    (& source-set.manifest-path)
    (& source-set.manifest-dir)
    (& source-set.sources)))

(define (package-source-files-digest
  [manifest-path : (& str)]
  [manifest-dir : (& str)]
  [sources : (& svec.Vec)]) : ResultPackageSourceDigestDiagnostic
  (let
    [root : String (compiler_load.compiler-load-normalize-path manifest-dir)]
    [count : i64 (svec.len sources)]
    [hash0 : i64
      (package-source-binding-hash-u64
        (package-source-binding-hash-u64
          (package-source-binding-hash-string
            (package-source-binding-hash-u64
              1
              (string.string-length package-source-binding-domain))
            (string.copy (& package-source-binding-domain)))
          package-source-binding-schema-version)
        count)]
    [index : i64 0]
    [hash : i64 hash0]
    [previous-relative : String ""]
    (when
      (<= count 0)
      (return
        (Err
          (InvalidSourceSet
            "package source set must contain at least one source"))))
    (while (< index count)
      (let
        [path : String (svec.get sources index "")]
        [relative : String (package-source-binding-relative-path root path)]
        (cond
          [(= (string.string-length relative) 0)
            (return
              (Err
                (InvalidSourceSet
                  (package-source-binding-invalid-set-error
                    manifest-path
                    path
                    "source path is not a safe nonempty relative path under package root"))))]
          [(if (= (string.string-length previous-relative) 0)
              false
              (not
                (package-source-string-less?
                  (owned_view.compiler-owned-shared-view previous-relative)
                  (owned_view.compiler-owned-shared-view relative))))
            (return
              (Err
                (InvalidSourceSet
                  (package-source-binding-invalid-set-error
                    manifest-path
                    path
                    "source paths must be unique and in deterministic order"))))]
          [(not (package-source-relative-parent-eligible? root relative true))
            (return
              (Err
                (InvalidSourceSet
                  (package-source-binding-invalid-set-error
                    manifest-path
                    path
                    "source is excluded by package discovery policy"))))]
          [else
            (match (fs.try-file-kind-no-follow (& path))
              [(ErrFsFileKind io-error)
                (return
                  (Err
                    (SourceReadFailure
                      (string.copy (& path))
                      (package-source-binding-read-error
                        manifest-path
                        path
                        io-error))))]
              [(OkFsFileKind kind)
                (if (not (package-source-include-kind? path kind))
                  (return
                    (Err
                      (InvalidSourceSet
                        (package-source-binding-invalid-set-error
                          manifest-path
                          path
                          "source is no longer a regular TypeLisp file"))))
                  (match (io.try-read-file (& path))
                    [(ErrIoBytes io-error)
                      (return
                        (Err
                          (SourceReadFailure
                            (string.copy (& path))
                            (package-source-binding-read-error
                              manifest-path
                              path
                              io-error))))]
                    [(OkIoBytes contents)
                      (let
                        [bytes : (__tl_dyn-array u8)
                          (byte_buf.to-array contents)]
                        (set!
                          hash
                          (package-source-binding-hash-source
                            hash
                            (owned_view.compiler-owned-shared-view relative)
                            bytes))
                        (set! previous-relative relative))]))])])
        (+= index 1)))
    (Ok hash)))

(define (package-source-binding-verification-from-admission
  [admission : tlci.TlciPackageSourceBindingAdmission])
  (:cold) : PackageSourceBindingVerification
  (match admission
    [(Match digest) (Match digest)]
    [(Mismatch expected actual) (Mismatch expected actual)]
    [(MissingOrLegacy) (MissingOrLegacy)]
    [(UnsupportedSchema schema) (UnsupportedSchema schema)]
    [(Malformed message) (Malformed message)]))

(define (package-source-verify-binding
  [source-set : PackageSourceSet]
  [rodata : (__tl_dyn-array u8)])
  (:cold) : PackageSourceBindingVerification
  (match (package-source-set-digest source-set)
    [(Err message) (Unreadable message)]
    [(Ok expected)
      (package-source-binding-verification-from-admission
        (tlci.tlci-package-source-binding-admit rodata expected))]))