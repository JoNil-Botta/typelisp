;; Decode the compiler's ordinary AMD64 COFF profile. Physical symbol slots
;; include auxiliary records and must be translated before creating graph edges.
(import linker_coff_import_reader as coff)
(import linker_archive_core as ar)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_explain as explain)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.byte_buf_core as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.hashmap)
(import stdlib.str_cat_runtime as cat)
(import (hashmap.hashmap String i64) as groups)
(import (vector.vector String core) as stems)
(import linker_coff_directive_reader as dr)
(import stdlib.vector)

(define code : i64
  1)
(define rodata : i64
  2)
(define data : i64
  3)
(define bss : i64
  4)
(define pdata : i64
  5)
(define xdata : i64
  6)
(define resource : i64
  7)
(define tls : i64
  8)
(define callbacks : i64
  9)
(define idata : i64
  10)
(define codeview : i64
  -2)

;; Metadata that never contributes to the image: CodeView types, linker
;; directives, and LLVM's advisory address-significance table (no ICF).
(define codeview-types : i64
  -3)
(define directives : i64
  -4)
(define advisory : i64
  -5)

(define (metadata? [class : i64]) : bool
  (< class -1))

(define max-bytes : i64
  536870912)

(define (code-flags? [flags : i64]) : bool
  (= (bit-and flags 0xe00000e0) 0x60000020))

(defstruct ObjectOrigin
  (member ar.ArchiveMemberId)
  (payload-offset i64))

(define (primary) : ObjectOrigin
  (ObjectOrigin (ar.ArchiveMemberId (ar.ArchiveIdentity 0 0) -1 -1) 0))

(define (object-label [origin : (& ObjectOrigin)] [at : i64]) : String
  (if (< origin.member.ordinal 0)
    "primary object"
    (cat.str-cat
      "archive "
      (string.int->string (cast origin.member.archive.input : i64))
      " member "
      (string.int->string origin.member.ordinal)
      " (header byte "
      (string.int->string origin.member.header-offset)
      ", archive byte "
      (string.int->string (+ origin.payload-offset at))
      ")")))

(define (debug-error
  [origin : (& ObjectOrigin)]
  [section : i64]
  [at : i64]
  [message : String]) : String
  (cat.str-cat
    "CodeView "
    (object-label origin at)
    " section "
    (string.int->string section)
    " object byte "
    (string.int->string at)
    ": "
    message))

;; The internal linker searches no default libraries and forwards nothing to
;; another linker, so every directive is either already satisfied by the
;; explicit link or rejected with its provenance.
(define (directives!
  [raw : (& r (__tl_dyn-array u8))]
  [origin : (& ObjectOrigin)]
  [index : i64]
  [h : i64]
  [libraries : (& stems.Vec)]) : graph.Status
  (let
    [section
      (dr.CoffDirectiveSection
        (object-label origin (le.read-u32 raw (+ h 20)))
        index
        ".drectve"
        (le.read-u32 raw (+ h 36))
        (le.read-u16 raw (+ h 32))
        (le.read-u16 raw (+ h 34)))]
    [records
      (match (dr.read-directives
        (& section)
        raw
        (le.read-u32 raw (+ h 20))
        (le.read-u32 raw (+ h 16))
        (& (dr.default-limits)))
        [(Ok records) records]
        [(Err error) (return (Err error.message))])]
    (for [i (iterator.range 0 records.len)]
      (let
        [r : (& records dr.CoffDirectiveRecord) (& (array-ref records.slots i))]
        [detail
          (match (& r.directive)
            [(DefaultLib name)
              (if (library-on-link? libraries name)
                ""
                (cat.str-cat
                  (string.copy (& r.spelling))
                  " names a library that is not on the link; add it as a native library or compile with /Zl"))]
            [(NoDefaultLibAll) ""]
            [(NoDefaultLib _) ""]
            [_
              (cat.str-cat
                (string.copy (& r.spelling))
                " is not supported by the internal PE linker")])]
        (unless
          (string.eq (& detail) "")
          (return
            (Err
              (dr.directive-error
                (& section)
                (dr.CoffDirectiveErrorKind.UnsupportedOption)
                r.start
                r.end
                detail).message)))))
    (Ok)))

;; `name` matches a library whose file stem equals it, ignoring ASCII case and
;; an optional `.lib` suffix, as the Microsoft linker resolves /DEFAULTLIB.
(define (library-on-link? [libraries : (& stems.Vec)] [name : (& str)]) : bool
  (let
    [wanted (lower-stem name)]
    (for [i (iterator.range 0 libraries.len)]
      (let
        [stem (lower-stem (& (array-ref libraries.slots i)))]
        (when (string.eq (& stem) (& wanted)) (return true))))
    false))

(define (lower-stem [path : (& str)]) : String
  (let
    [length (string.string-length path)]
    [start : i64 0]
    [out (buf.byte-buf-builder-with-capacity length)]
    (for [i (iterator.range 0 length)]
      (let
        [c (cast (string.string-ref path i) : i64)]
        (when (or (= c 47) (= c 92)) (set! start (+ i 1)))))
    (for [i (iterator.range start length)]
      (let
        [c (cast (string.string-ref path i) : i64)]
        (buf.byte-buf-builder-push
          (&mut out)
          (cast
            (if (and (>= c 65) (<= c 90))
              (+ c 32)
              c)
            : u8))))
    (when
      (and
        (>= out.len 4)
        (= (array-ref out.slots (- out.len 4)) (cast 46 : u8))
        (= (array-ref out.slots (- out.len 3)) (cast 108 : u8))
        (= (array-ref out.slots (- out.len 2)) (cast 105 : u8))
        (= (array-ref out.slots (- out.len 1)) (cast 98 : u8)))
      (-= out.len 4))
    (buf.byte-buf-builder-to-string (& out))))

(define (relocation-error
  [origin : (& ObjectOrigin)]
  [inspect? : bool]
  [section : i64]
  [at : i64]
  [message : String]) : String
  (if inspect?
    (debug-error origin section at message)
    message))

(define (section-class [name : (& n str)] [flags : i64]) : i64
  (let
    [end (string.index-of-byte name 0 (cast 36 : u8))]
    [base : (& n str)
      (string.substring-view
        name
        0
        (if (< end 0)
          (string.string-length name)
          end))]
    [protection (bit-and flags 0xe00000e0)]
    [metadata (bit-and flags (bit-not (cast 0x00f00000 : i64)))]
    ;; A release link may extract a debug-built archive member. CodeView
    ;; describes code but does not contribute to the image; /Gy places a
    ;; function's symbols and lines in an associative COMDAT `.debug$S`.
    (when
      (= (bit-and metadata (bit-not (cast 0x01001000 : i64))) 0x42000040)
      (cond
        [(string.eq name ".debug$S") (return codeview)]
        [(string.eq name ".debug$T") (return codeview-types)]
        [else unit]))
    (when
      (and (string.eq name ".drectve") (= metadata 0x00000a00))
      (return directives))
    (when
      (and (string.eq name ".llvm_addrsig") (= metadata 0x00000800))
      (return advisory))
    (when (!= (bit-and flags (bit-not (cast 0xe1f010e0 : i64))) 0) (return -1))
    (cond
      [(and (code-flags? flags) (string.eq base ".text")) code]
      [(and
          (= protection 0x40000040)
          (or (string.eq base ".rdata") (string.eq base ".rodata")))
        rodata]
      [(and
          (= protection 0xc0000040)
          (or (string.eq base ".data") (string.eq base ".rodata")))
        data]
      [(and (= protection 0xc0000080) (string.eq base ".bss")) bss]
      [(and (= protection 0x40000040) (string.eq base ".pdata")) pdata]
      [(and (= protection 0x40000040) (string.eq base ".xdata")) xdata]
      [(and (= protection 0x40000040) (string.eq base ".rsrc")) resource]
      [(and
          (or
            (= protection 0xc0000080)
            (= protection 0xc0000040)
            (= protection 0x40000040))
          (string.eq base ".tls"))
        tls]
      [(and
          (or (= protection 0xc0000040) (= protection 0x40000040))
          (string.is-string-prefix-at name ".CRT$XL" 0))
        callbacks]
      [else -1])))

(define (name-at
  [raw : (& r (__tl_dyn-array u8))]
  [at : i64]
  [strings : i64]
  [section? : bool]) : String
  (let
    [start at]
    [end (+ at 8)]
    [long : i64 -1]
    (cond
      [(and section? (= (le.byte-le-at raw at) 47))
        (set! long 0)
        (for [j (iterator.range (+ at 1) end)]
          (let
            [c (le.byte-le-at raw j)]
            (when (= c 0) (break))
            (when (or (< c 48) (> c 57)) (return ""))
            (set! long (+ (* long 10) (- c 48)))))]
      [(and (not section?) (= (le.read-u32 raw at) 0))
        (set! long (le.read-u32 raw (+ at 4)))]
      [else unit])
    (when
      (>= long 0)
      (set! end (+ strings (le.read-u32 raw strings)))
      (set! start (+ strings long))
      (when (or (< long 4) (>= start end)) (return "")))
    (let
      [i start]
      (while (and (< i end) (!= (le.byte-le-at raw i) 0))
        (when (>= (- i start) 4096) (return ""))
        (+= i 1))
      (if (and (>= long 0) (= i end))
        ""
        (coff.copy-text raw start (- i start) false)))))

(defstruct Section
  (flags i64)
  (kind i64)
  (parent i64)
  (discard bool)
  (definition bool))

(define (width [kind : i64]) : i64
  (cond
    [(= kind 1) 8]
    [(= kind 10) 2]
    [(or (and (>= kind 2) (<= kind 9)) (= kind 11)) 4]
    [else 0]))

(define (file-symbol? [raw : (& r (__tl_dyn-array u8))] [s : i64]) : bool
  ;; IMAGE_SYM_CLASS_FILE in IMAGE_SYM_DEBUG; its auxiliary records hold the name.
  (and
    (= (le.byte-le-at raw (+ s 16)) 103)
    (= (le.read-u16 raw (+ s 12)) 0xfffe)))

(define (object!
  [g : (&mut graph.Graph)]
  [keys : (&mut groups.Map)]
  [raw : (& r (__tl_dyn-array u8))]
  [origin : (& ObjectOrigin)]
  [inspect? : bool]
  [libraries : (& stems.Vec)]) : graph.Status
  (when
    (or
      (< (array-length raw) 20)
      (!= (le.read-u16 raw 0) 0x8664)
      (!= (le.read-u16 raw 16) 0)
      (not (coff.object-tables-fit? raw false)))
    (return (Err "invalid AMD64 COFF tables")))
  (let
    [n (le.read-u16 raw 2)]
    [symtab (le.read-u32 raw 8)]
    [count (le.read-u32 raw 12)]
    [strings (+ symtab (* count 18))]
    [base g.sections.len]
    [sections (__tl_make-array Section n)]
    [payload-budget symtab]
    [name-budget (+ 65536 (* 4 (array-length raw)))]
    [reloc-budget symtab]
    (when
      (or (= count 0) (> count 4194304) (> (+ n base) 1048576))
      (return (Err "unsupported COFF section or symbol count")))
    (for [i (iterator.range 0 n)]
      (let
        [h (+ 20 (* i 40))]
        [flags (le.read-u32 raw (+ h 36))]
        [align-code (bit-and 15 (shr flags 20))]
        [name (name-at raw h strings true)]
        [class (section-class (& name) flags)]
        [size (le.read-u32 raw (+ h 16))]
        [offset (le.read-u32 raw (+ h 20))]
        [uninitialized (= (bit-and flags 0x80) 0x80)]
        (when
          (or
            (= class -1)
            (> size max-bytes)
            (> align-code 13)
            (and uninitialized (!= offset 0))
            (and (not uninitialized) (= size 0) (> offset symtab))
            (and (not uninitialized) (> size payload-budget))
            (and
              (not uninitialized)
              (> size 0)
              (or
                (< offset (+ 20 (* n 40)))
                (not (reader.range-present? symtab offset size)))))
          (return
            (Err
              (relocation-error
                origin
                (and inspect? (string.eq (& name) ".debug$S"))
                (+ i 1)
                h
                "unsupported COFF section or invalid extent"))))
        (unless uninitialized (set! payload-budget (- payload-budget size)))
        (let
          [payload
            (__tl_make-array
              u8
              (if uninitialized
                0
                size))]
          (unless
            uninitialized
            (buf.byte-buf-builder-copy-array-range-into
              (&mut payload)
              0
              raw
              offset
              size))
          (let
            [section
              (graph.LinkSection
                name
                class
                (if (= align-code 0)
                  16
                  (shl 1 (- align-code 1)))
                size
                payload
                -1
                -1
                0)]
            ;; Metadata describes or directs the link but never contributes.
            (if (metadata? class)
              (graph.add-metadata-section! g section)
              (graph.add-section! g section))))
        (when
          (= class directives)
          (try (directives! raw origin (+ i 1) h libraries)))
        (set! (array-ref sections i).flags flags)))
    ;; Record selection before admitting any symbols so a duplicate associative
    ;; child cannot become the winner just because it precedes its parent.
    (let
      [i : i64 0]
      (while (< i count)
        (let
          [s (+ symtab (* i 18))]
          [sec (- (le.read-u16 raw (+ s 12)) 1)]
          [storage (le.byte-le-at raw (+ s 16))]
          [aux (le.byte-le-at raw (+ s 17))]
          (when
            (or (>= (+ i aux) count) (and (> aux 1) (not (file-symbol? raw s))))
            (return (Err "invalid COFF auxiliary record")))
          (when
            (and (= aux 1) (not (file-symbol? raw s)))
            (unless
              (and
                (= storage 3)
                (>= sec 0)
                (< sec n)
                (not (array-ref sections sec).definition))
              (return (Err "unsupported COFF auxiliary symbol")))
            (let
              [kind (le.byte-le-at raw (+ s 32))]
              [comdat (!= 0 (bit-and (array-ref sections sec).flags 0x1000))]
              (set! (array-ref sections sec).definition true)
              (set! (array-ref sections sec).kind kind)
              (unless
                (= comdat (!= kind 0))
                (return (Err "COFF COMDAT flag mismatch")))
              (cond
                [(= kind 5)
                  (let
                    [owner (- (le.read-u16 raw (+ s 30)) 1)]
                    (when
                      (or (< owner 0) (>= owner n) (= owner sec))
                      (return (Err "invalid associative COMDAT owner")))
                    (set! (array-ref sections sec).parent owner))]
                [(or (= kind 1) (= kind 2))
                  ;; The key is the first symbol after the section's own,
                  ;; external or static (a /Gy static function). A static
                  ;; key is local to its object, as its symbol is, so no
                  ;; other object's section can share its selection.
                  (let
                    [k (+ s 36)]
                    [class (le.byte-le-at raw (+ k 16))]
                    (unless
                      (and
                        (< (+ i 2) count)
                        (or (= class 2) (= class 3))
                        (= (le.read-u16 raw (+ k 12)) (+ sec 1)))
                      (return (Err "missing COMDAT key")))
                    (let
                      [key (name-at raw k strings false)]
                      (when
                        (string.eq (& key) "")
                        (return (Err "empty COMDAT key")))
                      (cond
                        [(= class 3) unit]
                        [(>=
                            (groups.lookup-value-or
                              (groups.get-borrowed keys (& key))
                              -1)
                            0)
                          (let
                            [first
                              (groups.lookup-value-or
                                (groups.get-borrowed keys (& key))
                                -1)]
                            (explain.note!
                              (&mut g.explain)
                              (if (= kind 1)
                                explain.symbol-duplicate
                                explain.symbol-comdat-loser)
                              (& key)
                              first
                              (+ base sec))
                            (when
                              (= kind 1)
                              (return
                                (Err
                                  (graph.fail!
                                    g
                                    (graph.DuplicateSymbol)
                                    (cat.str-cat
                                      "duplicate symbol: "
                                      key
                                      (explain.duplicate-note
                                        (& g.explain)
                                        first
                                        (+ base sec)))))))
                            (set! (array-ref sections sec).discard true))]
                        [else (groups.insert-ref! keys key (+ base sec))])))]
                [(!= kind 0) (return (Err "unsupported COMDAT selection"))]
                [else unit])))
          (+= i (+ 1 aux)))))
    (for [i (iterator.range 0 n)]
      (let
        [kind (array-ref sections i).kind]
        (when
          (and (!= (bit-and (array-ref sections i).flags 0x1000) 0) (= kind 0))
          (return (Err "missing COMDAT section definition")))
        (when
          (= kind 5)
          (let
            [p (array-ref sections i).parent]
            (unless
              (or
                (= (array-ref sections p).kind 1)
                (= (array-ref sections p).kind 2))
              (return (Err "invalid associative COMDAT chain")))
            (set! (array-ref sections i).discard (array-ref sections p).discard)
            ;; The child follows its owner; the pair is one COMDAT group. The
            ;; owner is never associative itself, so every chain is one level
            ;; and acyclic by construction; marking needs no owner validation.
            ;; Associative CodeView is metadata: it is retained through its
            ;; owner and never marks anything itself.
            (if (metadata? (array-ref g.sections.slots (+ base i)).class)
              (try (graph.link! g (+ base p) (+ base i) (gc.DebugDependency)))
              (begin
                (try (graph.link! g (+ base p) (+ base i) (gc.Associative)))
                (try (graph.link! g (+ base i) (+ base p) (gc.GroupMember)))))))
        (when
          (array-ref sections i).discard
          (set! (array-ref g.sections.slots (+ base i)).class -1)
          (graph.discard! g (+ base i) (gc.ComdatLoser)))
        (when
          (and
            (or (= kind 1) (= kind 2))
            (not (array-ref sections i).discard)
            (= (array-ref g.sections.slots (+ base i)).class code))
          (graph.foldable! g (+ base i)))
        ;; Non-COMDAT sections of an extracted object and prevailing callback
        ;; slots are roots. Associative slots follow their owner.
        (when
          (and
            (or
              (= kind 0)
              (and
                (!= kind 5)
                (= (array-ref g.sections.slots (+ base i)).class callbacks)))
            (not (metadata? (array-ref g.sections.slots (+ base i)).class)))
          (graph.root!
            g
            (+ base i)
            (if (= (array-ref g.sections.slots (+ base i)).class callbacks)
              (gc.TlsCallback)
              (gc.Forced))))))
    (let
      [mapping (__tl_make-array i64 count)]
      [i : i64 0]
      (while (< i count)
        (let
          [s (+ symtab (* i 18))]
          [sec (le.read-u16 raw (+ s 12))]
          [storage (le.byte-le-at raw (+ s 16))]
          [value (le.read-u32 raw (+ s 8))]
          [aux (le.byte-le-at raw (+ s 17))]
          [name (name-at raw s strings false)]
          [common (and (= sec 0) (> value 0))]
          [id
            (cond
              [(file-symbol? raw s) graph.absent]
              [(= sec 0) graph.undefined]
              [(= sec 65535) graph.absolute]
              [(<= sec n) (+ base (- sec 1))]
              [else graph.absent])]
          ;; A source-file name names nothing a relocation may reach.
          (when (file-symbol? raw s) (+= i (+ aux 1)) (continue))
          (when
            (or
              (string.eq (& name) "")
              (= id graph.absent)
              (and (!= storage 2) (!= storage 3))
              (and (= sec 0) (!= storage 2))
              (and common (> value max-bytes))
              (and (>= id 0) (> value (array-ref g.sections.slots id).size)))
            (return (Err "unsupported COFF symbol")))
          (set! name-budget (- name-budget (string.string-length (& name))))
          (when
            (< name-budget 0)
            (return (Err "COFF symbol names exceed input budget")))
          (when
            common
            (let
              [alignment : i64 1]
              (while (and (< alignment value) (< alignment 32))
                (set! alignment (* alignment 2)))
              (set! id g.sections.len)
              (graph.add-section!
                g
                (graph.LinkSection
                  ".bss"
                  bss
                  alignment
                  value
                  (__tl_make-array u8 0)
                  -1
                  -1
                  0))))
          (set! (array-ref mapping i) (+ g.symbols.len 1))
          (try
            (graph.add-symbol!
              g
              (graph.LinkSymbol
                name
                (if (and
                  (> sec 0)
                  (< sec 65535)
                  (= storage 2)
                  (array-ref sections (- sec 1)).discard)
                  graph.undefined
                  id)
                (if common
                  0
                  value)
                (= storage 2)
                false
                false
                common
                0
                0
                (if common
                  value
                  0))))
          (+= i (+ aux 1))))
      (for [j (iterator.range 0 n)]
        (let
          [h (+ 20 (* j 40))]
          [p (le.read-u32 raw (+ h 24))]
          [nr (le.read-u16 raw (+ h 32))]
          [section (+ base j)]
          [debug?
            (and
              inspect?
              (= (array-ref g.sections.slots section).class codeview))]
          [length (array-length (array-ref g.sections.slots section).bytes)]
          (when
            (!= (bit-and (array-ref sections j).flags 0x01000000) 0)
            (unless
              (and
                (= nr 65535)
                (reader.range-present? symtab p 10)
                (= (le.read-u32 raw (+ p 4)) 0)
                (= (le.read-u16 raw (+ p 8)) 0))
              (return
                (Err
                  (relocation-error
                    origin
                    debug?
                    (+ j 1)
                    p
                    "bad COFF relocation overflow marker"))))
            (set! nr (- (le.read-u32 raw p) 1))
            (when
              (< nr 65535)
              (return
                (Err
                  (relocation-error
                    origin
                    debug?
                    (+ j 1)
                    p
                    "short COFF relocation overflow table"))))
            (+= p 10))
          (when
            (> (* nr 10) reloc-budget)
            (return
              (Err
                (relocation-error
                  origin
                  debug?
                  (+ j 1)
                  (+ h 32)
                  "COFF relocation budget exceeded"))))
          (set! reloc-budget (- reloc-budget (* nr 10)))
          (unless
            (reader.range-present? symtab p (* nr 10))
            (return
              (Err
                (relocation-error
                  origin
                  debug?
                  (+ j 1)
                  (+ h 24)
                  "bad COFF relocation extent"))))
          (let
            [used
              (__tl_make-array
                u8
                (if (= nr 0)
                  0
                  (/ (+ length 7) 8)))]
            (for [r (iterator.range 0 nr)]
              (let
                [row (+ p (* r 10))]
                [off (le.read-u32 raw row)]
                [idx (le.read-u32 raw (+ row 4))]
                [kind (le.read-u16 raw (+ row 8))]
                [w (width kind)]
                [invalid
                  (cond
                    [(= w 0) (+ row 8)]
                    [(not (reader.range-present? length off w)) row]
                    [(or (>= idx count) (= (array-ref mapping idx) 0))
                      (+ row 4)]
                    [else -1])]
                (when
                  (>= invalid 0)
                  (return
                    (Err
                      (relocation-error
                        origin
                        debug?
                        (+ j 1)
                        invalid
                        "invalid AMD64 relocation"))))
                (for [k (iterator.range off (+ off w))]
                  (let
                    [byte (/ k 8)]
                    [mask (cast (shl 1 (% k 8)) : u8)]
                    (when
                      (!= (bit-and (array-ref used byte) mask) (cast 0 : u8))
                      (return
                        (Err
                          (relocation-error
                            origin
                            debug?
                            (+ j 1)
                            row
                            "overlapping AMD64 relocation sites"))))
                    (set!
                      (array-ref used byte)
                      (bit-or (array-ref used byte) mask))))
                ;; CodeView depends on the code it describes, never the reverse.
                (let
                  [owner
                    (array-ref g.symbols.slots (- (array-ref mapping idx) 1)).section]
                  (when
                    (and
                      (= (array-ref g.sections.slots section).class codeview)
                      (>= owner 0))
                    (try (graph.link! g owner section (gc.DebugDependency)))))
                (graph.add-edge!
                  g
                  section
                  (graph.LinkEdge (- (array-ref mapping idx) 1) off kind 0 -1))))))))
    (Ok)))