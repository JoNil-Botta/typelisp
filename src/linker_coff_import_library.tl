;; Deterministic Microsoft AMD64 import libraries (#7127) from a normalized
;; export table and DLL basename. Every non-PRIVATE export becomes one short
;; import member after the DLL's three support objects; the owned archive
;; writer's import-library profile lays out both `/` linker members and `//`.
;; The finished archive is read back through linker_coff_library_reader before
;; its bytes are returned.
;; `validate` sizes the archive from the table alone and admits it against the
;; archive limits the writer is given and the import-library limits the reader
;; admits an import library under, before any member is built. Under the import-library limits the
;; u16 member space is what bounds a table: 65532 non-PRIVATE exports.
(import compiler_archive as archives)
(import compiler_object_archive as object)
(import linker_archive_core as ar)
(import linker_coff_import_member_writer as imports)
(import linker_coff_library_reader as mslib)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.hashmap)
(import stdlib.vector)
(import (sort.vec String) as name_sort)
(import (vector.vector String) as names)
(import (hashmap.hashmap String i64) as name_ranks)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

;; One final export. `emitted-name` is the PE export-name-table spelling, ""
;; for NONAME. kind: code=0, data=1, const=2. PRIVATE exports stay in the DLL
;; contract (and its name table) but get no import member.
(defstruct CoffExport
  (public-name String)
  (emitted-name String)
  (ordinal i64)
  (kind i64)
  (private bool))

(defenum ResultImportLibrary
  (:must-use)
  (Ok String)
  (Err String))

;; The DLL stem names the descriptor and null-thunk symbols: the basename
;; without its last extension.
(define (dll-stem [dll : (& str)]) : String
  (let
    [dot : i64 -1]
    (for [i (iterator.range 0 (string.string-length dll))]
      (when (= (string.string-ref dll i) '.') (set! dot i)))
    (if (> dot 0)
      (string.substring dll 0 dot)
      (string.copy dll))))

(define (export-error [i : i64] [message : (& str)]) : ResultImportLibrary
  (Err
    (cat.str-cat
      (cat.str-cat "export " (string.int->string i))
      (cat.str-cat ": " (string.copy message)))))

;; The archive the table becomes, from string lengths alone: the three
;; support objects and one short import per non-PRIVATE export, every member
;; named by the DLL basename. Code and const imports index the public name and
;; its `__imp_` symbol; data imports only the `__imp_` symbol.
(define (archive-totals
  [dll : (& str)]
  [exports : (& e (__tl_dyn-array CoffExport))]) : archives.LayoutTotals
  (let
    [dll-size (string.string-length dll)]
    [stem-size (string.string-length (& (dll-stem dll)))]
    [long? (> dll-size 15)]
    [members : i64 3]
    [symbols : i64 3]
    [symbol-bytes : i64
      (+
        (imports.coff-import-descriptor-size stem-size)
        (string.string-length "__NULL_IMPORT_DESCRIPTOR")
        (imports.coff-import-null-thunk-size stem-size))]
    [body : i64
      (+
        (archives.member-size
          (imports.coff-import-descriptor-bytes dll-size stem-size))
        (archives.member-size imports.coff-import-null-descriptor-bytes)
        (archives.member-size (imports.coff-import-null-thunk-bytes stem-size)))]
    (for [i (iterator.range 0 (array-length exports))]
      (let
        [e : (& e CoffExport) (& (array-ref exports i))]
        [name-size (string.string-length (& e.public-name))]
        (unless
          e.private
          (+= members 1)
          (+=
            body
            (archives.member-size
              (imports.coff-import-short-bytes name-size dll-size)))
          (if (= e.kind 1)
            (begin
              (+= symbols 1)
              (+= symbol-bytes (+ 6 name-size)))
            (begin
              (+= symbols 2)
              (+= symbol-bytes (+ 6 (* 2 name-size))))))))
    (archives.LayoutTotals
      members
      (if long?
        (+ dll-size 1)
        0)
      (if long?
        (archives.long-name-retained dll-size)
        0)
      (* members (archives.name-work dll-size))
      symbols
      symbol-bytes
      body)))

;; The table's archive fits `limits` (the writer's) and the reader's
;; import-library limits, and its member payloads fit the member writer's byte
;; budget.
(define (fits?
  [dll : (& str)]
  [exports : (& e (__tl_dyn-array CoffExport))]
  [limits : (& ar.ArchiveLimits)]) : bool
  (let
    [totals (archive-totals dll exports)]
    [dll-size (string.string-length dll)]
    [payload : i64
      (imports.coff-import-support-bytes
        dll-size
        (string.string-length (& (dll-stem dll))))]
    (for [i (iterator.range 0 (array-length exports))]
      (let
        [e : (& e CoffExport) (& (array-ref exports i))]
        (unless
          e.private
          (+=
            payload
            (imports.coff-import-short-bytes
              (string.string-length (& e.public-name))
              dll-size)))))
    (and
      (archives.admits? (& totals) true limits)
      (archives.admits? (& totals) true (& (archives.import-library-limits)))
      (<= payload imports.coff-import-max-payload))))

;; Ordinals are unique in 1..65535; public and emitted names are unique.
;; Linear in the table, and the archive size is admitted before any table-sized
;; allocation.
(define (validate
  [dll : (& str)]
  [exports : (& e (__tl_dyn-array CoffExport))]
  [limits : (& ar.ArchiveLimits)]) : ResultImportLibrary
  (unless
    (fits? dll exports limits)
    (return (Err "export table exceeds import library limits")))
  (let
    [count (array-length exports)]
    [ordinals (__tl_make-array bool 65536)]
    [publics (name_ranks.with-capacity count)]
    [emitted (name_ranks.with-capacity count)]
    (for [i (iterator.range 0 count)]
      (let
        [e : (& e CoffExport) (& (array-ref exports i))]
        (when
          (or (< e.ordinal 1) (> e.ordinal 65535))
          (return (export-error i "invalid ordinal")))
        (when
          (or (< e.kind 0) (> e.kind 2))
          (return (export-error i "invalid kind")))
        (unless
          (imports.coff-import-valid-name? (& e.public-name) true)
          (return (export-error i "invalid public name")))
        (unless
          (or
            (= (string.string-length (& e.emitted-name)) 0)
            (imports.coff-import-valid-name? (& e.emitted-name) true))
          (return (export-error i "invalid emitted name")))
        (when
          (array-ref ordinals e.ordinal)
          (return (export-error i "duplicate ordinal")))
        (set! (array-ref ordinals e.ordinal) true)
        (when
          (name_ranks.contains-borrowed? (& publics) (& e.public-name))
          (return (export-error i "duplicate public name")))
        (name_ranks.insert-ref!
          (&mut publics)
          (string.copy (& e.public-name))
          i)
        (when
          (> (string.string-length (& e.emitted-name)) 0)
          (when
            (name_ranks.contains-borrowed? (& emitted) (& e.emitted-name))
            (return (export-error i "duplicate emitted name")))
          (name_ranks.insert-ref!
            (&mut emitted)
            (string.copy (& e.emitted-name))
            i))))
    (Ok "")))

;; Each emitted name's zero-based position in the unsigned-byte sorted export
;; name table, PRIVATE names included: the loader's hint into the DLL's name
;; pointer table. (llvm-dlltool writes the DEF ordinal there instead.)
(define (hints [exports : (& e (__tl_dyn-array CoffExport))]) : name_ranks.Map
  (let
    [table (names.with-capacity (array-length exports))]
    (for [i (iterator.range 0 (array-length exports))]
      (let
        [name (& (array-ref exports i).emitted-name)]
        (when
          (> (string.string-length name) 0)
          (names.push-ref! (&mut table) (string.copy name)))))
    (name_sort.sort! (&mut table) sort.string-less?)
    (let
      [ranks (name_ranks.with-capacity table.len)]
      (for [i (iterator.range 0 table.len)]
        (name_ranks.insert-ref!
          (&mut ranks)
          (string.copy (& (array-ref table.slots i)))
          i))
      ranks)))

;; Ordinal mode for NONAME; otherwise the first of exact, no-prefix and
;; undecorate whose transform reproduces the emitted name. EXPORTAS is
;; unsupported.
(define (plan [ranks : (& r name_ranks.Map)] [e : (& e CoffExport)]) : imports.CoffImportPlan
  (if (= (string.string-length (& e.emitted-name)) 0)
    (imports.CoffImportPlan
      (string.copy (& e.public-name))
      ""
      e.ordinal
      0
      e.kind
      0)
    (let
      [found
        (imports.coff-import-name-mode (& e.public-name) (& e.emitted-name))]
      [mode : i64
        (if (< found 0)
          4
          found)]
      (imports.CoffImportPlan
        (string.copy (& e.public-name))
        (string.copy (& e.emitted-name))
        0
        (name_ranks.lookup-value-or
          (name_ranks.get-borrowed ranks (& e.emitted-name))
          0)
        e.kind
        mode))))

(define (archive-member [member : (& m imports.CoffImportMember)]) : object.Member
  (let
    [summary (object.empty-summary)]
    (for [i (iterator.range 0 (array-length member.index-symbols))]
      (match (object.record-export!
        (&mut summary)
        (& (array-ref member.index-symbols i))
        i)
        [(Ok) unit]
        [(Err _) unit]))
    (object.Member
      (string.copy (& member.archive-name))
      (Windows)
      (object.Object (string.copy (& member.payload)) summary))))

(define (plan-matches?
  [want : (& p imports.CoffImportPlan)]
  [got : (& g imports.CoffImportPlan)]) : bool
  (and
    (string.eq (& want.public-name) (& got.public-name))
    (string.eq (& want.import-name) (& got.import-name))
    (= want.ordinal got.ordinal)
    (= want.hint got.hint)
    (= want.kind got.kind)
    (= want.name-mode got.name-mode)))

;; Read the archive back: both linker members holding every index symbol, the
;; three support objects in order and one short import per plan, each
;; classified from its own bytes.
(define (verify
  [bytes : (& b str)]
  [dll : (& str)]
  [stem : (& str)]
  [plans : (& p (__tl_dyn-array imports.CoffImportPlan))]
  [symbols : i64]) : ResultImportLibrary
  (match (mslib.read
    dll
    bytes
    (ar.ArchiveIdentity (cast 0 : u64) (cast 0 : u64)))
    [(Failed why) (Err why)]
    [(Library library)
      (let
        [members (& library.directory.members)]
        [found : i64 0]
        [count (array-length plans)]
        (when
          (or
            (< library.second-index-member 0)
            (!= (array-length library.hints) symbols))
          (return (Err "import library index does not read back")))
        (for [i (iterator.range 0 (array-length members))]
          (let
            [m (& (array-ref members i))]
            (unless
              m.special
              (let
                [raw
                  (buf.to-array
                    (buf.from-bytes-range
                      (buf.str-as-bytes bytes)
                      m.payload-offset
                      m.payload-size))]
                [ok : bool
                  (match (mslib.classify
                    (& raw)
                    (ar.clone-archive-member-id (& m.id)))
                    [(ImportDescriptor name)
                      (and (= found 0) (string.eq (& name) dll))]
                    [(NullImportDescriptor) (= found 1)]
                    [(NullThunk name)
                      (and (= found 2) (string.eq (& name) stem))]
                    [(ShortImport r)
                      (and
                        (>= found 3)
                        (< (- found 3) count)
                        (string.eq (& r.dll-spelling) dll)
                        (plan-matches?
                          (& (array-ref plans (- found 3)))
                          (& r.plan)))]
                    [_ false])]
                (unless
                  ok
                  (return
                    (Err
                      (cat.str-cat
                        "import library member does not read back: "
                        (string.int->string i)))))
                (+= found 1)))))
        (if (= found (+ count 3))
          (Ok "")
          (Err "import library member count does not read back")))]))

(define (write [dll : (& str)] [exports : (& e (__tl_dyn-array CoffExport))]) : ResultImportLibrary
  (write-with-limits dll exports (archives.import-library-limits)))

;; `limits` bounds the archive layout; the read-back keeps the reader's
;; import-library limits, which `validate` also admits the table against.
(define (write-with-limits
  [dll : (& str)]
  [exports : (& e (__tl_dyn-array CoffExport))]
  [limits : ar.ArchiveLimits]) : ResultImportLibrary
  (match (validate dll exports (& limits))
    [(Err why) (return (Err why))]
    [(Ok _) unit])
  (let
    [stem (dll-stem dll)]
    [ranks (hints exports)]
    [count : i64 0]
    (for [i (iterator.range 0 (array-length exports))]
      (unless (array-ref exports i).private (+= count 1)))
    (let
      [plans (__tl_make-array imports.CoffImportPlan count)]
      [n : i64 0]
      (for [i (iterator.range 0 (array-length exports))]
        (let
          [e (& (array-ref exports i))]
          (unless
            e.private
            (set! (array-ref plans n) (plan (& ranks) e))
            (+= n 1))))
      (match (imports.coff-import-members
        (string.copy dll)
        (string.copy (& stem))
        (& plans))
        [(Err why) (Err why)]
        [(Ok members)
          (let
            [rows (__tl_make-array object.Member (array-length members))]
            [symbols : i64 0]
            (for [i (iterator.range 0 (array-length members))]
              (+= symbols (array-length (array-ref members i).index-symbols))
              (set!
                (array-ref rows i)
                (archive-member (& (array-ref members i)))))
            (match (archives.encode-import-library rows limits)
              [(Err why) (Err why)]
              [(Ok bytes)
                (let
                  [text (buf.to-string bytes)]
                  (match (verify (& text) dll (& stem) (& plans) symbols)
                    [(Err why) (Err why)]
                    [(Ok _) (Ok text)]))]))]))))