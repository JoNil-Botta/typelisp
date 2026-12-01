;; Archive physical identities are independent of their spelling. Index exactly
;; once, then extract members only as selected sections demand a definition.
(import compiler_runtime_bindings as runtime)
(import compiler_archive as archives)
(import linker_archive_core as ar)
(import linker_ar_dialect_reader as index)
(import linker_coff_import_reader as coff)
(import linker_pe_input as input)
(import linker_pe_imports as imp)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.io)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.vector)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import (vector.vector Member core) as members)
(import (vector.vector String core) as strings)
(import (vector.vector i64 core) as work)

(defstruct Member
  (file i64)
  (id ar.ArchiveMemberId)
  (offset i64)
  (size i64)
  (loaded bool))

(defstruct Libraries
  (files strings.Vec)
  (members members.Vec)
  (index names.Map)
  (keys names.Map)
  (bytes i64))

(define (new) : Libraries
  (Libraries
    (strings.new)
    (members.new)
    (names.with-capacity 256)
    (names.with-capacity 128)
    0))

(define (index! [libs : (&mut Libraries)] [raw : (& raw str)] [file : i64]) : graph.Status
  (let
    [limits (archives.default-limits)]
    [identity (ar.ArchiveIdentity (cast file : u64) (cast 0 : u64))]
    [profile (archives.profile true)]
    ;; The owned archive writer uses 0644. SDK and LLVM libraries can
    ;; include file type bits in the same octal field.
    (set! (array-ref profile.numbers 3).maximum 65535)
    (match (ar.scan raw identity (& profile) limits)
      [(ScanFailed _) (Err "malformed COFF archive")]
      [(Scanned directory)
        (let
          [n (array-length directory.members)]
          [base libs.members.len]
          (unless
            (and (> n 0) (string.is-string-prefix-at raw "/               " 8))
            (return (Err "COFF archive lacks a first linker member")))
          (match (ar.new-session (& directory))
            [(SessionFailed _) (return (Err "invalid COFF archive directory"))]
            [(SessionReady session)
              (let
                [first : (& directory ar.ArchiveMember)
                  (& (array-ref directory.members 0))]
                [entry
                  (index.ArMember
                    (SymbolIndex 4 false false)
                    0
                    0
                    first.payload-offset
                    first.payload-size)]
                [check
                  (index.ArCheck
                    true
                    (index.ArError (BadName) identity -1 -1 0 (cast 0 : u64))
                    session.work-left
                    (- limits.max-retained-bytes (* n ar.retained-member-bytes)))]
                [hints
                  (index.read-index!
                    (&mut check)
                    (& directory)
                    (&mut session)
                    (& entry)
                    (GnuSystemV))]
                (unless
                  check.ok
                  (return (Err "invalid COFF archive symbol index")))
                ;; Microsoft's second linker member provides a sorted view of
                ;; the same definitions. C84 checks its member offsets, names
                ;; and ordinals against the physical first-index identities.
                ;; LLVM can include a NUL in the payload to align it to 2 bytes.
                (when
                  (and
                    (> n 1)
                    (string.is-string-prefix-at
                      raw
                      "/               "
                      (array-ref directory.members 1).id.header-offset))
                  (let
                    [prefix : i64
                      (if (and
                        (> n 2)
                        (string.is-string-prefix-at
                          raw
                          "//              "
                          (array-ref directory.members 2).id.header-offset))
                        3
                        2)]
                    (archives.strict-index!
                      (&mut check)
                      (& directory)
                      (& hints)
                      prefix
                      true
                      2)
                    (unless
                      check.ok
                      (return (Err "inconsistent COFF archive linker members")))))
                (for [i (iterator.range 0 n)]
                  (let
                    [m : (& directory ar.ArchiveMember)
                      (& (array-ref directory.members i))]
                    (members.push-ref!
                      (&mut libs.members)
                      (Member
                        file
                        (ar.clone-archive-member-id (& m.id))
                        m.payload-offset
                        m.payload-size
                        false))))
                (for [i (iterator.range 0 (array-length hints))]
                  (let
                    [h : (& hints index.ArSymbolHint) (& (array-ref hints i))]
                    [name : (& raw str)
                      (string.substring-view raw h.name-offset h.name-size)]
                    (when
                      (or
                        (= h.name-size 0)
                        (> h.name-size 4096)
                        (array-ref directory.members h.target.ordinal).special)
                      (return (Err "invalid COFF archive index target")))
                    (when
                      (<
                        (names.lookup-value-or
                          (names.get-borrowed (& libs.index) name)
                          -1)
                        0)
                      (names.insert-ref!
                        (&mut libs.index)
                        (string.copy name)
                        (+ base h.target.ordinal))))))])
          (Ok))])))

(define (open! [libs : (&mut Libraries)] [path : (& str)]) : graph.Status
  (match (io.try-read-file path)
    [(ErrIoBytes error) (Err (io.error-message error))]
    [(OkIoBytes contents)
      (let
        [raw (buf.to-string contents)]
        (+= libs.bytes (string.string-length (& raw)))
        (when
          (> libs.bytes input.max-bytes)
          (return (Err "COFF archives exceed input limit")))
        (try (index! libs (& raw) libs.files.len))
        (strings.push-ref! (&mut libs.files) raw)
        (Ok))]))

(define (extract!
  [g : (&mut graph.Graph)]
  [libs : (&mut lib Libraries)]
  [s : (&mut imp.State)]
  [id : i64]) : graph.Status
  (let
    [m : (& lib Member) (& (array-ref libs.members.slots id))]
    [raw
      (buf.to-array
        (buf.from-bytes-range
          (buf.str-as-bytes (& (array-ref libs.files.slots m.file)))
          m.offset
          m.size))]
    (when m.loaded (return (Err "COFF archive index names missing definition")))
    (if (and (>= (array-length raw) 20) (= (le.read-u16 (& raw) 0) 0))
      (match (coff.read
        (& raw)
        (ar.clone-archive-member-id (& m.id))
        (& (coff.default-limits)))
        [(ShortImport r) (try (imp.add! g s (& r.dll-key) (& r.plan)))]
        [_ (return (Err "invalid short import member"))])
      (try (input.object! g (&mut libs.keys) (& raw))))
    (set! (array-ref libs.members.slots id).loaded true)
    (Ok)))

(define (enqueue-children!
  [g : (&mut graph.Graph)]
  [q : (&mut work.Vec)]
  [owner : i64]
  [stop : i64]) : unit
  (let
    [child (array-ref g.sections.slots owner).first-child]
    (while (!= child stop)
      (graph.enqueue! g q child)
      (set! child (array-ref g.sections.slots child).next-child))))

(define (select-symbol!
  [g : (&mut graph.Graph)]
  [s : (&mut imp.State)]
  [q : (&mut work.Vec)]
  [replaceable : (&mut names.Map)]
  [id : i64]) : unit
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
    (when (>= dest 0) (graph.enqueue! g q dest))))

(define (select!
  [g : (&mut graph.Graph)]
  [libs : (&mut Libraries)]
  [s : (&mut imp.State)]) : graph.Status
  (let
    [q (work.new)]
    [replaceable (names.with-capacity 8)]
    [at : i64 0]
    (enqueue-children! g (&mut q) 0 -1)
    (let
      [start (graph.global g (& runtime.windows-process-entry))]
      (when
        (or (< start 0) (< (array-ref g.symbols.slots start).section 0))
        (return (Err "missing _tl_start")))
      (select-symbol! g s (&mut q) (&mut replaceable) start))
    (while (< at q.len)
      (let
        [src (array-ref q.slots at)]
        [peer (array-ref g.sections.slots src).group-peer]
        [e (array-ref g.sections.slots src).first-edge]
        (when
          (< (array-ref g.sections.slots src).class 0)
          (return (Err "reference to discarded COFF section")))
        (enqueue-children! g (&mut q) src -1)
        (when (>= peer 0) (graph.enqueue! g (&mut q) peer))
        (while (>= e 0)
          (let
            [ref (array-ref g.edges.slots e).symbol]
            [id (graph.winner g ref)]
            (when
              (< id 0)
              (let
                [name (string.copy (& (array-ref g.symbols.slots ref).name))]
                [member
                  (names.lookup-value-or
                    (names.get-borrowed (& libs.index) (& name))
                    -1)]
                [first g.symbols.len]
                [previous (array-ref g.sections.slots 0).first-child]
                (if (>= member 0)
                  (try (extract! g libs s member))
                  (if (string.eq (& name) "_tls_index")
                    (let
                      [sec g.sections.len]
                      (imp.section! g ".data" input.data 4 4)
                      (try (imp.symbol! g name sec 0 true)))
                    (try (imp.builtin! g s (& name)))))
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
                      (select-symbol! g s (&mut q) (&mut replaceable) i))))
                (enqueue-children! g (&mut q) 0 previous)
                (set! id (graph.winner g ref))
                (when
                  (< id 0)
                  (return
                    (Err "archive member does not define requested symbol")))))
            (select-symbol! g s (&mut q) (&mut replaceable) id)
            (set! e (array-ref g.edges.slots e).next)))
        (+= at 1)))
    (Ok)))