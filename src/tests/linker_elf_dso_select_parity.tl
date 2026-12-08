;; GNU ld parity for DSO provider selection (#8293), run by
;; tools/elf-static-oracle/dso-parity.sh:
;;
;;   parity --dso-select REFERENCE INPUT... -- PROFILE-FILE...
;;
;; reads every INPUT in order as a relocatable object, archive, shared object
;; or linker script. Every INPUT and PROFILE-FILE is declared by its full path
;; and leaf name under one search root, which is the whole profile: a script's
;; paths and every transitive DT_NEEDED must resolve there. The selection is
;; printed, then its DT_NEEDED order and each provider's needed-version set
;; are compared with REFERENCE, the same link made by GNU ld.
(import linker_elf_dso_select as select)
(import linker_elf_dso_reader as dso)
(import linker_elf_object_reader as elf)
(import linker_elf_dynamic as dynamic)
(import linker_elf_version_codec as versions)
(import linker_elf_static_input as input)
(import linker_ar_dialect_reader as ar)
(import linker_archive_core as archive)
(import linker_script_subset as script)
(import linker_static_graph as graph)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

;; Symbols GNU ld defines in an x86-64 dynamic executable.
(define (output-defined! [request : (&mut select.SelectRequest)]) : unit
  (let
    [names : (Array String 18)
      (array
        "_GLOBAL_OFFSET_TABLE_"
        "_DYNAMIC"
        "__ehdr_start"
        "__executable_start"
        "__GNU_EH_FRAME_HDR"
        "__init_array_start"
        "__init_array_end"
        "__fini_array_start"
        "__fini_array_end"
        "__preinit_array_start"
        "__preinit_array_end"
        "__bss_start"
        "_edata"
        "_end"
        "_etext"
        "edata"
        "end"
        "etext")]
    (for [i (iterator.range 0 18)]
      (select.define-output! request (string.copy (& (array-ref names i)))))))

(defenum BodyResult
  (Ok select.InputBody)
  (Err String))

(define (object-request) : elf.ElfReadRequest
  (elf.ElfReadRequest
    (elf.ElfIdentity (cast 1 : u64) (cast 0 : u64))
    (elf.default-limits)))

(define (object-body [path : (& str)] [bytes : (& b (__tl_dyn-array u8))]) : BodyResult
  (let
    [request : elf.ElfReadRequest (object-request)]
    (match (elf.read-object bytes (& request))
      [(ReadFailed error)
        (Err
          (cat.str-cat
            path
            ": unreadable ELF object at byte "
            (string.int->string error.offset)))]
      [(ReadObject object)
        (Ok (select.ObjectInput (select.object-view (& object))))])))

(define (archive-body [path : (& str)] [contents : (& byte_buf.ByteBuf)]) : BodyResult
  (let
    ;; `text` aliases `contents`, which outlives it.
    [text : String
      (unsafe
        (input.file-text contents))]
    [request : elf.ElfReadRequest (object-request)]
    (match (ar.read
      (& text)
      (archive.ArchiveIdentity (cast 1 : u64) (cast 0 : u64))
      (ar.GnuSystemV)
      (archive.ArchiveLimits
        input.max-input
        16384
        67108864
        4
        1048576
        1
        536870912))
      [(ReadFailed error) (Err (ar.error-message path (& error)))]
      [(ReadArchive lib)
        (let
          [members (select.new-members)]
          (for [m (iterator.range 0 (array-length lib.members))]
            (let
              [member : ar.ArMember (array-ref lib.members m)]
              (match member.kind
                [(Ordinary)
                  (let
                    [raw : (__tl_dyn-array u8)
                      (input.member-bytes
                        (& text)
                        member.content-offset
                        member.content-size)]
                    (match (elf.read-object (& raw) (& request))
                      [(ReadFailed error)
                        (return
                          (Err
                            (cat.str-cat
                              path
                              ": member "
                              (string.int->string m)
                              " is unreadable at byte "
                              (string.int->string error.offset))))]
                      [(ReadObject object)
                        (select.add-member!
                          (&mut members)
                          (select.object-view (& object)))]))]
                [_ unit])))
          (Ok (select.ArchiveInput members)))])))

(define (dso-body [path : (& str)] [bytes : (& b (__tl_dyn-array u8))]) : BodyResult
  (let
    [request : dso.DsoReadRequest
      (dso.DsoReadRequest
        (elf.ElfIdentity (cast 1 : u64) (cast 0 : u64))
        (dso.default-limits))]
    (match (dso.read-dso bytes (& request))
      [(ReadFailed error)
        (Err (cat.str-cat path ": unreadable DSO field " (& error.field)))]
      [(ReadDso object)
        (match (select.dso-view (& object))
          [(ViewReady view) (Ok (select.DsoInput view))]
          [(ViewFailed error)
            (Err (cat.str-cat path ": unreadable DSO field " (& error.field)))])])))

(define (script-body [path : (& str)] [bytes : (& b (__tl_dyn-array u8))]) : BodyResult
  (let
    [limits : script.LinkerScriptLimits (script.default-limits)]
    (match (script.read-linker-script path bytes (& limits))
      [(Ok read) (Ok (select.ScriptInput read))]
      [(Err error) (Err (string.copy (& error.message)))])))

;; Whether `bytes` begins with `prefix`.
(define (starts-with?
  [bytes : (& b (__tl_dyn-array u8))]
  [prefix : (& p (Array i64 8))]
  [n : i64]) : bool
  (and
    (>= (array-length bytes) n)
    (all? [i (iterator.range 0 n)]
      (= (cast (array-ref bytes i) : i64) (array-ref prefix i)))))

(define (read-body [path : (& str)]) : BodyResult
  (match (io.try-read-file path)
    [(ErrIoBytes e) (Err (io.error-message e))]
    [(OkIoBytes contents)
      (cond
        [(starts-with?
            (& contents.slots)
            (& (array 33 60 97 114 99 104 62 10))
            8)
          (archive-body path (& contents))]
        [(and
            (starts-with? (& contents.slots) (& (array 127 69 76 70 0 0 0 0)) 4)
            (> contents.len 17))
          (if (= (array-ref contents.slots 16) (cast 3 : u8))
            (dso-body path (& contents.slots))
            (object-body path (& contents.slots)))]
        [else (script-body path (& contents.slots))])]))

(define (needed-line [s : (& sel select.DsoSelection)] [k : i64]) : String
  (let
    [p : (& sel select.NeededProvider) (& (array-ref s.needed.slots k))]
    [line : String (string.copy (& p.name))]
    (for [j (iterator.range 0 p.versions.len)]
      (set! line (cat.str-cat line " " (& (array-ref p.versions.slots j).name))))
    line))

(define (contains-word? [line : (& str)] [word : (& str)]) : bool
  (let
    [with-spaces : String (cat.str-cat " " line " ")]
    [needle : String (cat.str-cat " " word " ")]
    (string.contains (& with-spaces) (& needle))))

(define (word-count [line : (& str)]) : i64
  (let
    [count : i64 1]
    [at : i64 (string.index-of-byte line 0 (cast 32 : u8))]
    (while (>= at 0)
      (set! count (+ count 1))
      (set! at (string.index-of-byte line (+ at 1) (cast 32 : u8))))
    count))

;; Compare one GNU Verneed file entry with the selection's provider row.
(define (compare-needs
  [s : (& select.DsoSelection)]
  [file : (& str)]
  [gnu : (& str)]) : graph.Status
  (for [k (iterator.range 0 s.needed.len)]
    (when
      (string.eq (& (array-ref s.needed.slots k).name) file)
      (let
        [ours : String (needed-line s k)]
        (if (= (word-count (& ours)) (word-count gnu))
          (let
            [rest : i64 (string.index-of-byte gnu 0 (cast 32 : u8))]
            [i : i64 (+ rest 1)]
            (while (> rest 0)
              (let
                [next : i64 (string.index-of-byte gnu i (cast 32 : u8))]
                [end : i64
                  (if (< next 0)
                    (string.string-length gnu)
                    next)]
                [version : String (string.substring gnu i (- end i))]
                (unless
                  (contains-word? (& ours) (& version))
                  (return
                    (Err
                      (cat.str-cat
                        "version mismatch: GNU ld `"
                        gnu
                        "`, ours `"
                        ours
                        "`"))))
                (set! rest next)
                (set! i (+ end 1))))
            (return (Ok)))
          (return
            (Err
              (cat.str-cat
                "version mismatch: GNU ld `"
                gnu
                "`, ours `"
                ours
                "`")))))))
  (Err
    (cat.str-cat "GNU ld needs versions of " file ", which was not selected")))

(define (compare [s : (& select.DsoSelection)] [reference : (& str)]) : graph.Status
  (match (io.try-read-file reference)
    [(ErrIoBytes e) (Err (io.error-message e))]
    [(OkIoBytes contents)
      (let
        [request : dso.DsoReadRequest
          (dso.DsoReadRequest
            (elf.ElfIdentity (cast 2 : u64) (cast 0 : u64))
            (dso.default-limits))]
        (match (dso.read-dso (& contents.slots) (& request))
          [(ReadFailed error)
            (Err (cat.str-cat reference ": unreadable field " (& error.field)))]
          [(ReadDso object)
            (let
              [needed : i64 0]
              [check : dso.DsoCheck (dso.new-check (& request))]
              (for [i (iterator.range 0 (array-length object.entries))]
                (let
                  [entry : (& object dso.DsoDynamic)
                    (& (array-ref object.entries i))]
                  (when
                    (= entry.tag dynamic.dt-needed)
                    (let
                      [name : String
                        (select.span-string object.bytes (& entry.name))]
                      (io.print "gnu-ld needed {}\n" (& name))
                      (unless
                        (and
                          (< needed s.needed.len)
                          (string.eq
                            (& (array-ref s.needed.slots needed).name)
                            (& name)))
                        (return
                          (Err
                            (cat.str-cat
                              "DT_NEEDED "
                              (string.int->string needed)
                              " differs from GNU ld's "
                              name))))
                      (set! needed (+ needed 1))))))
              (unless
                (= needed s.needed.len)
                (return
                  (Err "the selection has more DT_NEEDED entries than GNU ld")))
              (let
                [compared : i64 0]
                (match object.versions
                  [(Unversioned) unit]
                  [(Versioned table)
                    (for [i (iterator.range 0 table.needs.records.len)]
                      (let
                        [record : (& table versions.VersionRecord)
                          (& (array-ref table.needs.records.slots i))]
                        [file : elf.ElfSpan
                          (dso.name-span!
                            object.bytes
                            (& object.strings)
                            (cast record.file : u64)
                            (&mut check)
                            0)]
                        [line : String
                          (select.span-string object.bytes (& file))]
                        [file-name : String (string.copy (& line))]
                        (for [j (iterator.range 0 record.aux.len)]
                          (let
                            [span : elf.ElfSpan
                              (dso.name-span!
                                object.bytes
                                (& object.strings)
                                (cast (array-ref record.aux.slots j).name : u64)
                                (&mut check)
                                0)]
                            (set!
                              line
                              (cat.str-cat
                                line
                                " "
                                (select.span-string object.bytes (& span))))))
                        (io.print "gnu-ld verneed {}\n" (& line))
                        (try (compare-needs s (& file-name) (& line)))
                        (set! compared (+ compared 1))))])
                (for [k (iterator.range 0 s.needed.len)]
                  (when
                    (> (array-ref s.needed.slots k).versions.len 0)
                    (set! compared (- compared 1))))
                (if (and check.ok (= compared 0))
                  (Ok)
                  (Err "Verneed providers differ from GNU ld"))))]))]))

;; Run --dso-select from argument `first` on.
(define (run [first : i64]) : graph.Status
  (let
    [request : select.SelectRequest (select.new-request)]
    [reference : String (io.arg first)]
    [profile : bool false]
    (output-defined! (&mut request))
    (select.add-event! (&mut request) (select.SearchRoot "profile"))
    (for [i (iterator.range (+ first 1) (io.arg-count))]
      (let
        [path : String (io.arg i)]
        (if (string.eq (& path) "--")
          (set! profile true)
          (match (read-body (& path))
            [(Err message) (return (Err message))]
            [(Ok body)
              (let
                [file : i64
                  (select.add-file! (&mut request) (string.copy (& path)) body)]
                (select.declare!
                  (&mut request)
                  "profile"
                  (fs.basename (& path))
                  (string.copy (& path))
                  file)
                (unless
                  profile
                  (select.add-event! (&mut request) (select.UseFile file))))]))))
    (let
      [selection : select.DsoSelection (select.select (& request))]
      (io.print "{}" (select.render (& selection) (& request)))
      (unless
        (= selection.diagnostics.len 0)
        (return (Err "the selection has diagnostics")))
      (try (compare (& selection) (& reference)))
      (io.print "dso-select parity: ok\n")
      (Ok))))

(define (main) : i64
  (match (if (string.eq (& (io.arg 1)) "--dso-select")
    (run 2)
    (graph.Status.Err
      "usage: --dso-select REFERENCE INPUT... -- PROFILE-FILE..."))
    [(Ok) 0]
    [(Err e)
      (io.eprint "{}\n" e)
      1]))