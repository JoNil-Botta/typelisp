;; Archive physical identities are independent of their spelling. Index exactly
;; once, then extract members only as selected sections demand a definition.
(import compiler_runtime_bindings as runtime)
(import compiler_archive as archives)
(import linker_archive_core as ar)
(import linker_ar_dialect_reader as index)
(import linker_coff_import_reader as coff)
(import linker_coff_object_reader as cor)
(import linker_pe_input as input)
(import linker_pe_imports as imp)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_explain as explain)
(import stdlib.byte_buf as buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.vector)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import (hashmap.hashmap String SymbolHint) as hints)
(import (vector.vector Member core) as members)
(import (vector.vector Library core) as files)
(import (vector.vector Object core) as objects)
(import (vector.vector String core) as paths)

(defstruct Object
  (origin input.ObjectOrigin)
  (first-section i64)
  (raw (__tl_dyn-array u8))
  (coff cor.CoffObject))

(defstruct Inspection
  (enabled bool)
  (objects objects.Vec))

(define (inspection [enabled : bool]) : Inspection
  (Inspection
    enabled
    (if enabled
      (objects.new)
      (objects.Vec (__tl_make-array Object 0) 0))))

(define (admit!
  [g : (&mut graph.Graph)]
  [keys : (&mut names.Map)]
  [libraries : (& paths.Vec)]
  [inspect : (&mut Inspection)]
  [origin : input.ObjectOrigin]
  [raw : (__tl_dyn-array u8)]) : graph.Status
  (match (cor.read (& raw) (& (cor.default-limits)))
    [(Object o) (admit-object! g keys libraries inspect origin raw o)]
    [(ShortImport) (Err "a short import object is not a linkable COFF object")]
    [(Failed e) (Err (cor.describe (& e)))]))

(define (admit-object!
  [g : (&mut graph.Graph)]
  [keys : (&mut names.Map)]
  [libraries : (& paths.Vec)]
  [inspect : (&mut Inspection)]
  [origin : input.ObjectOrigin]
  [raw : (__tl_dyn-array u8)]
  [o : cor.CoffObject]) : graph.Status
  (let
    [first g.sections.len]
    (explain.open-input!
      (&mut g.explain)
      (if (< origin.member.ordinal 0)
        -1
        (cast origin.member.archive.input : i64))
      origin.member.ordinal
      ""
      first)
    (try
      (input.object! g keys (& raw) (& o) (& origin) inspect.enabled libraries))
    (explain.close-input! (&mut g.explain) g.sections.len)
    (when
      inspect.enabled
      (objects.push-ref! (&mut inspect.objects) (Object origin first raw o)))
    (Ok)))

(defstruct Member
  (file i64)
  (id ar.ArchiveMemberId)
  (offset i64)
  (size i64)
  (loaded bool))

(defstruct Library
  (path String)
  (bytes String))

;; PE selects from the first linker member (physical ordinal zero).
;; Entry and byte offsets fit in u32 under the archive reader's limits.
(defstruct SymbolHint
  (member i64)
  (entry u32)
  (offset u32))

(defstruct Libraries
  (files files.Vec)
  (members members.Vec)
  (index hints.Map)
  (keys names.Map)
  ;; Every archive on the link, as given, for /DEFAULTLIB checks.
  (paths paths.Vec)
  (bytes i64))

(define (new) : Libraries
  (Libraries
    (files.new)
    (members.new)
    (hints.with-capacity 256)
    (names.with-capacity 128)
    (paths.new)
    0))

(define (index! [libs : (&mut Libraries)] [path : (& str)] [raw : (& raw str)]) : graph.Status
  (let
    [file libs.files.len]
    [limits (archives.default-limits)]
    [identity (ar.ArchiveIdentity (cast file : u64) (cast 0 : u64))]
    [profile (index.profile (MicrosoftCoff))]
    (match (ar.scan raw identity (& profile) limits)
      [(ScanFailed error)
        (Err (index.error-message path (& (index.container-error error))))]
      [(Scanned directory)
        (let
          [count (array-length directory.members)]
          [base libs.members.len]
          ;; GNU-format COFF libraries have just the first linker member.
          [dialect : index.ArDialect
            (if (and
              (> count 1)
              (string.is-string-prefix-at
                raw
                (& archives.directory-name)
                (array-ref directory.members 1).id.header-offset))
              (MicrosoftCoff)
              (GnuSystemV))]
          (unless
            (and
              (> count 0)
              (string.is-string-prefix-at raw (& archives.directory-name) 8))
            (return
              (Err
                (index.diagnostic
                  path
                  -1
                  -1
                  8
                  "COFF archive lacks a first linker member"))))
          (match (index.resolve directory dialect)
            [(ReadFailed error) (Err (index.error-message path (& error)))]
            [(ReadArchive library)
              (when
                (>= library.second-index-member 0)
                (let
                  [check
                    (index.ArCheck
                      true
                      (index.ArError (IndexSize) identity 1 -1 0 (cast 0 : u64))
                      library.session.work-left
                      library.retained-left)]
                  [prefix : i64
                    (if (>= library.long-table-member 0)
                      3
                      2)]
                  (archives.strict-index!
                    (&mut check)
                    (& library.directory)
                    (& library.hints)
                    prefix
                    true
                    2
                    false)
                  (unless
                    check.ok
                    (return (Err (index.error-message path (& check.error)))))))
              (for [i (iterator.range 0 (array-length library.hints))]
                (let
                  [hint (& (array-ref library.hints i))]
                  (when
                    (or (= hint.name-size 0) (> hint.name-size 4096))
                    (return
                      (Err
                        (index.diagnostic
                          path
                          library.index-member
                          i
                          hint.name-offset
                          "invalid COFF archive index symbol length"))))))
              (for [i (iterator.range 0 count)]
                (let
                  [member (& (array-ref library.directory.members i))]
                  (members.push-ref!
                    (&mut libs.members)
                    (Member
                      file
                      (ar.clone-archive-member-id (& member.id))
                      member.payload-offset
                      member.payload-size
                      false))))
              (for [i (iterator.range 0 (array-length library.hints))]
                (let
                  [hint (& (array-ref library.hints i))]
                  [name
                    (string.substring-view raw hint.name-offset hint.name-size)]
                  (unless
                    (hints.contains-borrowed? (& libs.index) name)
                    (hints.insert-ref!
                      (&mut libs.index)
                      (string.copy name)
                      (SymbolHint
                        (+ base hint.target.ordinal)
                        (cast i : u32)
                        (cast hint.name-offset : u32))))))
              (Ok)]))])))

(define (open! [libs : (&mut Libraries)] [path : (& str)]) : graph.Status
  (paths.push-ref! (&mut libs.paths) (string.copy path))
  (match (io.try-read-file path)
    [(ErrIoBytes error) (Err (io.error-message error))]
    [(OkIoBytes contents)
      (let
        [raw (buf.to-string contents)]
        [size (string.string-length (& raw))]
        (when
          (> size (- input.max-bytes libs.bytes))
          (return
            (Err
              (index.diagnostic path -1 -1 0 "COFF archives exceed input limit"))))
        (try (index! libs path (& raw)))
        (+= libs.bytes size)
        (files.push-ref! (&mut libs.files) (Library (string.copy path) raw))
        (Ok))]))

(define (missing-definition [path : (& str)] [hint : SymbolHint]) : graph.Status
  (Err
    (index.diagnostic
      path
      0
      (cast hint.entry : i64)
      (cast hint.offset : i64)
      "COFF archive index names missing definition")))

(define (extract!
  [g : (&mut graph.Graph)]
  [libs : (&mut lib Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]
  [hint : SymbolHint]) : graph.Status
  (let
    [id hint.member]
    [m : (& lib Member) (& (array-ref libs.members.slots id))]
    [file (& (array-ref libs.files.slots m.file))]
    [path (& file.path)]
    [_ (when m.loaded (return (missing-definition path hint)))]
    [raw
      (buf.to-array
        (buf.from-bytes-range (buf.str-as-bytes (& file.bytes)) m.offset m.size))]
    ;; The full signature decides the shape; short imports have their own
    ;; reader.
    (match (cor.read (& raw) (& (cor.default-limits)))
      [(ShortImport)
        (match (coff.read
          (& raw)
          (ar.clone-archive-member-id (& m.id))
          (& (coff.default-limits)))
          [(ShortImport r) (try (imp.add! g s (& r.dll-key) (& r.plan)))]
          [(ReadFailed error)
            (return
              (Err
                (index.diagnostic
                  path
                  m.id.ordinal
                  -1
                  (+ m.offset error.offset)
                  error.field)))])]
      [(Failed error)
        (return
          (Err
            (index.diagnostic
              path
              m.id.ordinal
              -1
              (+ m.offset error.offset)
              (cor.describe (& error)))))]
      [(Object o)
        (match (admit-object!
          g
          (&mut libs.keys)
          (& libs.paths)
          inspect
          (input.ObjectOrigin (ar.clone-archive-member-id (& m.id)) m.offset)
          raw
          o)
          [(Ok) unit]
          [(Err reason)
            (return
              (Err (index.diagnostic path m.id.ordinal -1 m.offset reason)))])])
    (set! (array-ref libs.members.slots id).loaded true)
    (Ok)))

(define (select-symbol!
  [g : (&mut graph.Graph)]
  [s : (&mut imp.State)]
  [replaceable : (&mut names.Map)]
  [id : i64]
  [source : i64]) : graph.Status
  (let
    [dest (array-ref g.symbols.slots id).section]
    [row (array-ref g.symbols.slots id).info]
    (when
      (and
        (or
          (array-ref g.symbols.slots id).common
          (array-ref g.symbols.slots id).weak)
        (not
          (names.contains-borrowed?
            replaceable
            (& (array-ref g.symbols.slots id).name))))
      (names.insert-ref!
        replaceable
        (string.copy (& (array-ref g.symbols.slots id).name))
        id))
    (when (> row 0) (set! (array-ref s.rows.slots (- row 1)).needs-thunk true))
    (if (>= dest 0)
      (coff-status
        (gc.follow! (&mut g.gc) source (graph.node g dest) (gc.Relocation)))
      (Ok))))

;; Marking fails only when an edge reaches a discarded COMDAT loser or
;; CodeView metadata, neither of which may enter the image.
(define (coff-status [status : gc.Status]) : graph.Status
  (match status
    [(Ok) (Ok)]
    [(Err _) (Err "reference to discarded COFF section")]))

;; Marking drives archive extraction: an unresolved relocation loads its
;; member, whose sections enter as typed roots before the walk continues.
(define (select!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]
  [inspect : (&mut Inspection)]) : graph.Status
  (let
    [replaceable (names.with-capacity 8)]
    ;; Ledger files follow `libs.files`, so a member names its archive.
    (for [i (iterator.range 0 libs.files.len)]
      (explain.file! (&mut g.explain) (& (array-ref libs.files.slots i).path)))
    (try (graph.flush-roots! g))
    (let
      [start (graph.global g (& runtime.windows-process-entry))]
      (when
        (or (< start 0) (< (array-ref g.symbols.slots start).section 0))
        (return (Err "missing _tl_start")))
      (graph.root! g (array-ref g.symbols.slots start).section (gc.Entry))
      (select-symbol! g s (&mut replaceable) start -1)
      (try (graph.flush-roots! g)))
    (let
      [node (gc.next! (&mut g.gc))]
      (while (>= node 0)
        (try (coff-status (gc.expand! (&mut g.gc) node)))
        (let
          [e (array-ref g.sections.slots (gc.subject (& g.gc) node)).first-edge]
          (while (>= e 0)
            (let
              [ref (array-ref g.edges.slots e).symbol]
              [id (graph.winner g ref)]
              (when
                (< id 0)
                (let
                  [name (string.copy (& (array-ref g.symbols.slots ref).name))]
                  [hint
                    (hints.lookup-value-or
                      (hints.get-borrowed (& libs.index) (& name))
                      (SymbolHint -1 0 0))]
                  [first g.symbols.len]
                  (if (>= hint.member 0)
                    (let
                      [file (array-ref libs.members.slots hint.member).file]
                      [ordinal
                        (array-ref libs.members.slots hint.member).id.ordinal]
                      (try (extract! g libs s inspect hint))
                      (explain.note!
                        (&mut g.explain)
                        explain.member-loaded
                        (& name)
                        file
                        ordinal))
                    (if (string.eq (& name) "_tls_index")
                      (let
                        [sec g.sections.len]
                        (imp.section! g ".data" input.data 4 4 (gc.Tls))
                        (try (imp.symbol! g name sec 0 true)))
                      (let
                        [section (gc.subject (& g.gc) node)]
                        (match (imp.builtin! g s (& name))
                          [(Ok)
                            (explain.note!
                              (&mut g.explain)
                              explain.symbol-builtin
                              (& name)
                              section
                              -1)]
                          [(Err why)
                            (explain.note!
                              (&mut g.explain)
                              explain.symbol-unresolved
                              (& name)
                              section
                              -1)
                            (return (Err why))]))))
                  ;; Only the new symbols can have displaced a visited winner.
                  (unless
                    (names.is-empty? (& replaceable))
                    (for [i (iterator.range first g.symbols.len)]
                      (when
                        (and
                          (array-ref g.symbols.slots i).global
                          (names.contains-borrowed?
                            (& replaceable)
                            (& (array-ref g.symbols.slots i).name))
                          (= i (graph.winner g i)))
                        (try (select-symbol! g s (&mut replaceable) i node)))))
                  (try (graph.flush-roots! g))
                  (set! id (graph.winner g ref))
                  (when
                    (< id 0)
                    (when
                      (>= hint.member 0)
                      (let
                        [file (array-ref libs.members.slots hint.member).file]
                        (return
                          (missing-definition
                            (& (array-ref libs.files.slots file).path)
                            hint))))
                    (return
                      (Err "archive member does not define requested symbol")))))
              (try (select-symbol! g s (&mut replaceable) id node))
              (set! e (array-ref g.edges.slots e).next))))
        (set! node (gc.next! (&mut g.gc)))))
    (graph.gc-status (gc.finish! (&mut g.gc)))))