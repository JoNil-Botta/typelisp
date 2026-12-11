;; Real clang AMD64 objects through the internal PE link. The fixtures are the
;; static PE gate's own inputs, from `clang --target=x86_64-pc-windows-msvc -c`
;; (clang 23): `tools/pe-static-oracle/static-tls.s` (plus
;; `-Wa,-defsym,archive_tls=1` for the member) and its archive start object. A bigobj re-encoding links to the same image, directly and
;; as an archive member; CRT constructor tables are rejected by name; root
;; reasons are exact in the release and debug ledgers; and the GC-disabled
;; mode still produces a complete live plan. Each goes through the public
;; `linker.link`, `linker.link-debug` or `linker.resolve-graph!` over inputs
;; written to a scratch directory.
(import compiler_archive as archives)
(import compiler_backend_state as target)
(import compiler_object_archive as summary)
(import linker_coff_object_reader as cor)
(import linker_coff_object_reader_test_dump as dump)
(import linker_coff_object_reader_tests as fixture)
(import linker_explain as explain)
(import linker_explain_render as render)
(import linker_gc_core as gc)
(import linker_pe_base_reloc as reloc)
(import linker_pe_imports as imp)
(import linker_pe_input as input)
(import linker_pe_layout as layout)
(import linker_pe_resolve as resolve)
(import linker_pe_static as linker)
(import linker_pe_manifest as mf)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.test)

(include-bin start-bytes "fixtures/tls-start.bin")

(include-bin tls-bytes "fixtures/static-tls.bin")

(include-bin member-bytes "fixtures/static-tls-member.bin")

;; Real llvm-ar and llvm-dlltool libraries and their primaries; see
;; fixtures/coff_library_amd64/README.md.
(include-bin lazy-start "fixtures/coff_library_amd64/lazy-start.bin")

(include-bin descriptor-user "fixtures/coff_library_amd64/descriptor-user.bin")

(include-bin lazy-lib "fixtures/coff_library_amd64/lazy.lib.in")

(include-bin imports-lib "fixtures/coff_library_amd64/kernel32-imports.lib.in")

;; A GNU dlltool-topology library and its primary; see
;; fixtures/gnu_dlltool_amd64/README.md.
(include-bin gnu-start "fixtures/gnu_dlltool_amd64/gnu-start.bin")

(include-bin gnu-lib "fixtures/gnu_dlltool_amd64/libexample.a.in")

(define (owned [data : (& d (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (array-length data))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref out i) (array-ref data i)))
    out))

(define (check [status : graph.Status] [what : String]) : unit
  (match status
    [(Ok) unit]
    [(Err why)
      (test.assert-true false (string.copy (& why)))
      (test.assert-true false what)]))

;; A Windows archive holding `member`, indexed by the external definitions of
;; the ordinary object `source`.
(define (library-of
  [member : (__tl_dyn-array u8)]
  [source : (& s (__tl_dyn-array u8))]) : String
  (let
    [exports (summary.empty-summary)]
    (match (cor.read source (& (cor.default-limits)))
      [(Object o)
        (for [i (iterator.range 0 o.symbols.len)]
          (when
            (and
              (= (array-ref o.symbols.slots i).storage 2)
              (> (array-ref o.symbols.slots i).section 0))
            (match (summary.record-export!
              (&mut exports)
              (& (array-ref o.symbols.slots i).name)
              i)
              [(Ok) unit]
              [(Err _) (test.assert-true false "member export")])))]
      [_ (test.assert-true false "member is a COFF object")])
    (match (archives.encode
      (__tl_make-array
        (summary.Member
          "static-tls.obj"
          (target.CompilerBackendTarget.Windows)
          (summary.Object (buf.to-string (buf.from-array member)) exports)))
      (target.CompilerBackendTarget.Windows)
      (archives.default-limits))
      [(Ok bytes) (buf.to-string bytes)]
      [(Err why)
        (test.assert-true false why)
        ""])))

;; The archive writer's Windows archive holding the bigobj form of `member`.
(define (bigobj-library [member : (& d (__tl_dyn-array u8))]) : String
  (library-of (fixture.to-bigobj member) member))

;; The public link's inputs, written under `dir`: the primary object and,
;; unless `library` is "", one archive.
(defstruct Inputs
  (object String)
  (libraries process.ProcessStringList))

(define (inputs!
  [dir : (& str)]
  [primary : (__tl_dyn-array u8)]
  [library : String]) : Inputs
  (let
    [object (cat.str-cat (string.copy dir) "/primary.obj")]
    [archive (cat.str-cat (string.copy dir) "/tls.lib")]
    [bytes (buf.from-array primary)]
    [libs (process.args-empty)]
    (io.write-file (& object) (buf.as-bytes (& bytes)))
    (fs.remove-file-status (& archive))
    (unless
      (string.eq (& library) "")
      (io.write-file (& archive) (buf.str-as-bytes (& library)))
      (set! libs (process.args-cons archive libs)))
    (Inputs object libs)))

;; An image and the `--link-explain` ledger of the public release link.
(defstruct Linked
  (image String)
  (ledger String))

(define (link
  [dir : (& str)]
  [primary : (__tl_dyn-array u8)]
  [library : String]) : Linked
  (let
    [in (inputs! dir primary library)]
    [explained
      (linker.link
        (& in.object)
        (& in.libraries)
        (& (mf.none))
        0
        true
        "primary.exe")]
    [ledger (string.copy (& explained.explanation))]
    (match explained.result
      [(Linked image) (Linked (buf.to-string image.bytes) ledger)]
      [(NeedsHost why)
        (test.assert-true false why)
        (Linked "" ledger)]
      [(Failed failure)
        (test.assert-true false failure.message)
        (Linked "" ledger)])))

;; The `--debug --link-explain` ledger of the public debug link.
(define (debug-ledger
  [dir : (& str)]
  [primary : (__tl_dyn-array u8)]
  [library : String]) : String
  (let
    [in (inputs! dir primary library)]
    [explained
      (linker.link-debug
        (& in.object)
        (& in.libraries)
        (& (mf.none))
        0
        "primary.exe"
        "primary.pdb"
        true)]
    (match (& explained.result)
      [(Linked _) unit]
      [_ (test.assert-true false "debug link")])
    explained.explanation))

;; The public resolution (`linker.resolve-graph!`) and layout
;; (`linker.image!`) with section GC on or off, keeping the laid-out graph.
(defstruct Resolved
  (graph graph.Graph)
  (image String))

(define (resolve-with-gc
  [dir : (& str)]
  [primary : (__tl_dyn-array u8)]
  [library : String]
  [gc? : bool]) : Resolved
  (let
    [in (inputs! dir primary library)]
    [g (graph.new)]
    [s (imp.new)]
    [inspect (resolve.inspection false)]
    (explain.set-enabled! (&mut g.explain) true)
    (gc.set-enabled! (&mut g.gc) gc?)
    (check
      (linker.resolve-graph!
        (& in.object)
        (& in.libraries)
        (& (mf.none))
        (&mut s)
        (&mut inspect)
        (&mut g))
      "resolve")
    (match (linker.image! (&mut g) (& s) false (reloc.Fixed))
      [(Ok image) (Resolved g (buf.to-string image.bytes))]
      [(Err why)
        (test.assert-true false why)
        (Resolved g "")])))

;; With a dynamic base, the TLS directory's four virtual addresses and each
;; callback pointer are base relocation sites the verifier re-reads.
(define (has-site? [sites : (& (__tl_dyn-array i64))] [rva : i64]) : bool
  (for [i (iterator.range 0 (array-length sites))]
    (when (= (array-ref (deref sites) i) rva) (return true)))
  false)

(define (dynamic-tls-tests [dir : (& str)]) : unit
  (let
    [in
      (inputs!
        dir
        (owned (& start-bytes))
        (library-of (owned (& member-bytes)) (& member-bytes)))]
    [g (graph.new)]
    [s (imp.new)]
    [inspect (resolve.inspection false)]
    (check
      (linker.resolve-graph!
        (& in.object)
        (& in.libraries)
        (& (mf.none))
        (&mut s)
        (&mut inspect)
        (&mut g))
      "resolve")
    (match (linker.image! (&mut g) (& s) false (reloc.Dynamic))
      [(Ok image)
        (test.assert-true (> image.tls.first-callback 0) "TLS callbacks")
        (for [field (iterator.range 0 4)]
          (test.assert-true
            (has-site?
              (& image.relocations.sites)
              (+ image.tls.address (* 8 field)))
            "TLS directory address is rebased"))
        (test.assert-true
          (has-site?
            (& image.relocations.sites)
            (- image.tls.first-callback layout.base-va))
          "TLS callback pointer is rebased")]
      [(Err why) (test.assert-true false why)])))

(define (live-with [g : (& graph.Graph)] [reason : i64]) : i64
  (let
    [count : i64 0]
    (for [i (iterator.range 1 g.sections.len)]
      (let
        [node (graph.node g i)]
        (when
          (and
            (= (gc.outcome (& g.gc) node) gc.live)
            (= (gc.reason (& g.gc) node) reason))
          (+= count 1))))
    count))

(define (unreached [g : (& graph.Graph)]) : i64
  (let
    [count : i64 0]
    (for [i (iterator.range 1 g.sections.len)]
      (when
        (= (gc.outcome (& g.gc) (graph.node g i)) gc.unreached)
        (+= count 1)))
    count))

(define (bigobj-tests [dir : (& str)]) : unit
  ;; Each clang object reads to the same records in either format.
  (for [object
    (array
      (owned (& start-bytes))
      (owned (& tls-bytes))
      (owned (& member-bytes)))]
    (match (cor.read (& object) (& (cor.default-limits)))
      [(Object o)
        (match (cor.read
          (& (fixture.to-bigobj (& object)))
          (& (cor.default-limits)))
          [(Object big)
            (test.assert-string-eq
              (dump.shape (& big))
              (dump.shape (& o))
              "bigobj records")]
          [_ (test.assert-true false "bigobj form rejected")])]
      [_ (test.assert-true false "clang object rejected")]))
  (let
    [ordinary (link dir (owned (& tls-bytes)) "")]
    [big (link dir (fixture.to-bigobj (& tls-bytes)) "")]
    (test.assert-true
      (> (string.string-length (& ordinary.image)) 0)
      "ordinary image")
    (test.assert-true
      (string.eq (& ordinary.image) (& big.image))
      "bigobj links to the ordinary object's image"))
  (let
    [ordinary
      (link
        dir
        (owned (& start-bytes))
        (library-of (owned (& member-bytes)) (& member-bytes)))]
    [member
      (link dir (owned (& start-bytes)) (bigobj-library (& member-bytes)))]
    [both
      (link
        dir
        (fixture.to-bigobj (& start-bytes))
        (bigobj-library (& member-bytes)))]
    (test.assert-true
      (> (string.string-length (& ordinary.image)) 0)
      "archive image")
    (test.assert-true
      (string.eq (& ordinary.image) (& member.image))
      "a bigobj archive member extracts to the same image")
    (test.assert-true
      (string.eq (& ordinary.image) (& both.image))
      "bigobj primary and member link to the same image")))

;; `.CRT$XLC` renamed `.CRT$XCU`: nothing in the link runs initializers.
(define (constructor-tests) : unit
  (let
    [data (owned (& start-bytes))]
    [header : i64 -1]
    (match (cor.read (& data) (& (cor.default-limits)))
      [(Object o)
        (for [i (iterator.range 0 o.sections.len)]
          (when
            (string.eq (& (array-ref o.sections.slots i).name) ".CRT$XLC")
            (set! header (array-ref o.sections.slots i).header)))]
      [_ (test.assert-true false "start object")])
    (test.assert-true (>= header 0) "callback slot section")
    (set! (array-ref data (+ header 6)) (cast 67 : u8))
    (set! (array-ref data (+ header 7)) (cast 85 : u8))
    (let
      [g (graph.new)]
      [libs (resolve.new)]
      [inspect (resolve.inspection false)]
      (match (resolve.admit!
        (&mut g)
        (&mut libs.policy)
        (&mut inspect)
        (input.primary)
        data)
        [(Ok) (test.assert-true false "constructor table admitted")]
        [(Err why)
          (test.assert-string-eq
            why
            "unsupported COFF section .CRT$XCU: the internal PE linker links no CRT startup that runs C/C++ initializer or terminator tables"
            "constructor diagnostic")]))))

;; Startup (entry, TLS slot and directory, TLS callbacks) and dynamic import
;; metadata keep their exact reason IDs, and the release and debug
;; `--link-explain` ledgers both name them: each renders after layout.
(define (root-tests [dir : (& str)]) : unit
  (let
    [library (library-of (owned (& member-bytes)) (& member-bytes))]
    [resolved
      (resolve-with-gc
        dir
        (owned (& start-bytes))
        (string.copy (& library))
        true)]
    [g (& resolved.graph)]
    [release
      (link dir (owned (& start-bytes)) (string.copy (& library))).ledger]
    [debug (debug-ledger dir (owned (& start-bytes)) library)]
    (test.assert-i64-eq (gc.root-id (gc.Entry)) 1 "entry reason ID")
    (test.assert-i64-eq (gc.root-id (gc.Forced)) 2 "forced reason ID")
    (test.assert-i64-eq (gc.root-id (gc.Tls)) 5 "TLS reason ID")
    (test.assert-i64-eq (gc.root-id (gc.TlsCallback)) 6 "callback reason ID")
    (test.assert-i64-eq (gc.root-id (gc.TargetRuntime)) 7 "runtime reason ID")
    (let
      [entry (array-ref g.symbols.slots (graph.global g "_tl_start")).section]
      (test.assert-i64-eq
        (gc.reason (& g.gc) (graph.node g entry))
        1
        "the entry section is an entry root"))
    (test.assert-i64-eq (live-with g 1) 1 "one entry root")
    (test.assert-true (> (live-with g 2) 0) "extracted sections are forced")
    ;; The TLS index slot and the TLS directory.
    (test.assert-i64-eq (live-with g 5) 2 "TLS roots")
    (test.assert-true (> (live-with g 6) 0) "TLS callback roots")
    ;; The import directory/IAT and the import thunks.
    (test.assert-i64-eq (live-with g 7) 2 "import roots")
    (for [label
      (array
        "root: entry point"
        "root: forced"
        "root: thread-local storage"
        "root: TLS callback"
        "root: target runtime")]
      (test.assert-true
        (string.contains (& release) (& label))
        (cat.str-cat "release " (string.copy (& label))))
      (test.assert-true
        (string.contains (& debug) (& label))
        (cat.str-cat "debug " label)))))

;; With section GC disabled, nothing is left unreached and every section
;; that no other root holds is retained with its own reason. Section 0 is
;; not allocated, so it never enters the layout.
(define (gc-disabled-tests [dir : (& str)]) : unit
  (let
    [library (library-of (owned (& member-bytes)) (& member-bytes))]
    [on
      (resolve-with-gc
        dir
        (owned (& start-bytes))
        (string.copy (& library))
        true)]
    [off
      (resolve-with-gc
        dir
        (owned (& start-bytes))
        (string.copy (& library))
        false)]
    [again (resolve-with-gc dir (owned (& start-bytes)) library false)]
    [retained (gc.root-id (gc.RetainAll))]
    [ledger (render.render (& off.graph) render.default-max-rows)]
    (test.assert-i64-eq retained 8 "retain-all reason ID")
    (test.assert-i64-eq (unreached (& off.graph)) 0 "no section is unreached")
    (test.assert-i64-eq
      (live-with (& on.graph) retained)
      0
      "GC on retains nothing")
    (test.assert-true (> (live-with (& off.graph) retained) 0) "GC off retains")
    (test.assert-true
      (string.contains (& ledger) "root: section GC disabled")
      "ledger names the GC-disabled root")
    (test.assert-true
      (>=
        (string.string-length (& off.image))
        (string.string-length (& on.image)))
      "retained sections stay in the image")
    (test.assert-true
      (string.eq (& off.image) (& again.image))
      "deterministic image")
    (test.assert-true
      (string.eq
        (& ledger)
        (& (render.render (& again.graph) render.default-max-rows)))
      "deterministic ledger")))

;; `primary`, kernel32-imports.lib and lazy.lib written under `dir`, with the
;; libraries in that command-line order.
(define (lazy-inputs! [dir : (& str)] [primary : (__tl_dyn-array u8)]) : Inputs
  (let
    [object (cat.str-cat (string.copy dir) "/lazy-primary.obj")]
    [lazy (cat.str-cat (string.copy dir) "/lazy.lib")]
    [imports (cat.str-cat (string.copy dir) "/kernel32.lib")]
    [bytes (buf.from-array primary)]
    [lazy-bytes (buf.from-array (owned (& lazy-lib)))]
    [import-bytes (buf.from-array (owned (& imports-lib)))]
    (io.write-file (& object) (buf.as-bytes (& bytes)))
    (io.write-file (& lazy) (buf.as-bytes (& lazy-bytes)))
    (io.write-file (& imports) (buf.as-bytes (& import-bytes)))
    (Inputs
      object
      (process.args-cons imports (process.args-cons lazy (process.args-empty))))))

(define (remove-lazy-inputs! [dir : (& str)]) : unit
  (for [name (array "/lazy-primary.obj" "/lazy.lib" "/kernel32.lib")]
    (fs.remove-file-status (& (cat.str-cat (string.copy dir) name)))))

;; Archive members in the order the resolver loaded them, as
;; `symbol file:member`.
(define (load-order [dir : (& str)] [primary : (__tl_dyn-array u8)]) : String
  (let
    [in (lazy-inputs! dir primary)]
    [g (graph.new)]
    [s (imp.new)]
    [inspect (resolve.inspection false)]
    [out : String ""]
    (explain.set-enabled! (&mut g.explain) true)
    (check
      (linker.resolve-graph!
        (& in.object)
        (& in.libraries)
        (& (mf.none))
        (&mut s)
        (&mut inspect)
        (&mut g))
      "lazy resolve")
    (for [i (iterator.range 0 g.explain.records.len)]
      (let
        [r (& (array-ref g.explain.records.slots i))]
        (when
          (= r.code explain.member-loaded)
          (set!
            out
            (cat.str-cat
              out
              (string.copy (& (array-ref g.explain.names.slots r.name)))
              " "
              (string.int->string r.a)
              ":"
              (string.int->string r.b)
              "\n")))))
    out))

;; The public link's result: its ledger, or its failure.
(define (link-libraries [dir : (& str)] [primary : (__tl_dyn-array u8)]) : String
  (let
    [in (lazy-inputs! dir primary)]
    [explained
      (linker.link
        (& in.object)
        (& in.libraries)
        (& (mf.none))
        0
        true
        "primary.exe")]
    (match explained.result
      [(Linked _) (string.copy (& explained.explanation))]
      [(NeedsHost why) why]
      [(Failed failure) (string.copy (& failure.message))])))

;; Only demanded members load, in the order the walk reaches their symbols:
;; the entry section's edges load ExitProcess's short import and lazy.lib's
;; answer member, whose jump loads the first `second.obj` (the index names it
;; for the duplicate symbol). The other
;; `second.obj` and the three long-format import members never load, so the
;; link succeeds. Demanding a long-format import member fails with its
;; provenance.
(define (lazy-library-tests [dir : (& str)]) : unit
  (test.assert-string-eq
    (load-order dir (owned (& lazy-start)))
    "ExitProcess 0:5\nlib_answer 1:3\nlib_second 1:4\n"
    "demand order")
  (test.assert-true
    (string.contains
      (& (link-libraries dir (owned (& lazy-start))))
      "archive members: considered 3, loaded 3, skipped 0\n  kernel32.lib member 5 for `ExitProcess`: loaded\n  lazy.lib member 3 for `lib_answer`: loaded\n  lazy.lib member 4 for `lib_second`: loaded\n")
    "public link ledger")
  (let
    [failure (link-libraries dir (owned (& descriptor-user)))]
    (test.assert-true
      (string.contains
        (& failure)
        "/kernel32.lib member 3 at byte 980: null import descriptor member cannot be loaded; the internal PE linker builds import descriptors from short imports")
      (string.copy (& failure))))
  (remove-lazy-inputs! dir))

;; GNU dlltool per-symbol members (#11108) load lazily into the same import
;; rows short imports produce: code by name, data by name and code by
;; ordinal, all for the DLL the library's tail names. Head and tail never load.
(define (gnu-library-tests [dir : (& str)]) : unit
  (let
    [object (cat.str-cat (string.copy dir) "/gnu-primary.obj")]
    [library (cat.str-cat (string.copy dir) "/libexample.a")]
    [bytes (buf.from-array (owned (& gnu-start)))]
    [lib-bytes (buf.from-array (owned (& gnu-lib)))]
    (io.write-file (& object) (buf.as-bytes (& bytes)))
    (io.write-file (& library) (buf.as-bytes (& lib-bytes)))
    (let
      [libraries
        (process.args-cons (string.copy (& library)) (process.args-empty))]
      [g (graph.new)]
      [s (imp.new)]
      [inspect (resolve.inspection false)]
      [out : String ""]
      (check
        (linker.resolve-graph!
          (& object)
          (& libraries)
          (& (mf.none))
          (&mut s)
          (&mut inspect)
          (&mut g))
        "GNU import resolve")
      (for [i (iterator.range 0 s.rows.len)]
        (let
          [row (& (array-ref s.rows.slots i))]
          (set!
            out
            (cat.str-cat
              out
              (string.copy (& (array-ref s.dlls.slots row.dll)))
              " "
              (string.copy (& row.name))
              " "
              (string.int->string row.ordinal)
              " "
              (string.int->string row.kind)
              "\n"))))
      (test.assert-string-eq
        (& out)
        "example.dll  7 0\nexample.dll Data 0 1\nexample.dll Func 0 0\n"
        "GNU import rows")
      (let
        [explained
          (linker.link
            (& object)
            (& libraries)
            (& (mf.none))
            0
            true
            "primary.exe")]
        (match explained.result
          [(Linked _)
            (test.assert-true
              (string.contains
                (& explained.explanation)
                "archive members: considered 3, loaded 3, skipped 0\n")
              (string.copy (& explained.explanation)))]
          [(NeedsHost why) (test.assert-true false why)]
          [(Failed failure)
            (test.assert-true false (string.copy (& failure.message)))])))
    (fs.remove-file-status (& object))
    (fs.remove-file-status (& library))
    unit))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "target" "linker-pe-objects")
    [(ErrIoString _) 2]
    [(OkIoString dir)
      (bigobj-tests (& dir))
      (constructor-tests)
      (root-tests (& dir))
      (dynamic-tls-tests (& dir))
      (gc-disabled-tests (& dir))
      (lazy-library-tests (& dir))
      (gnu-library-tests (& dir))
      (fs.remove-file-status
        (& (cat.str-cat (string.copy (& dir)) "/primary.obj")))
      (fs.remove-file-status (& (cat.str-cat (string.copy (& dir)) "/tls.lib")))
      (fs.remove-dir-status (& dir))
      42]))