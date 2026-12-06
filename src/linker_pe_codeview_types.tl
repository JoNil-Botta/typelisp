;; CodeView type merge for /Z7 objects. Each object's `.debug$T` is one index
;; space shared by types and ids; records are split into the PDB's TPI and IPI
;; streams, every type index is rewritten, and identical rewritten records are
;; stored once. Objects and records are visited in admission order, so the
;; indices and bytes are deterministic. Records reach only earlier indices;
;; a forward-declared UDT is an ordinary record of its own.
(import linker_pe_input as input)
(import linker_pe_resolve as resolve)
(import linker_pdb_msf as msf)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.byte_buf_core as bytes)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.format)
(import stdlib.hashmap)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64 core) as ints)
(import (hashmap.hashmap String i64) as keys)
(cfg test (import stdlib.test))

(define first-index : i64
  0x1000)

;; A mapped index carries its stream in bit 32.
(define ipi-bit : i64
  0x100000000)
(define buckets : i64
  0x3ffff)

(defstruct Stream
  (records bytes.ByteBufBuilder)
  (hashes ints.Vec)
  (offsets ints.Vec)
  (seen keys.Map))

(defstruct Types
  (tpi Stream)
  (ipi Stream)
  ;; Each admitted object's own index space, mapped as `rewrite!` maps it.
  (maps (__tl_dyn-array ints.Vec)))

(defenum ResultTypes
  (Ok Types)
  (Err msf.Failure))

(define (stream) : Stream
  (Stream
    (bytes.byte-buf-builder-new)
    (ints.new)
    (ints.new)
    (keys.with-capacity 64)))

(define (empty) : Types
  (Types (stream) (stream) (__tl_make-array ints.Vec 0)))

(define (count [s : (& Stream)]) : i64
  s.hashes.len)

;; PDB hashStringV1 over little-endian 4-, 2- and 1-byte words.
(define (hash-v1 [data : (& bytes)]) : i64
  (let
    [length (buf.bytes-length data)]
    [hash : i64 0]
    [word : i64 0]
    (for [i (iterator.range 0 length)]
      (let
        [shift (* (% i 4) 8)]
        (set!
          word
          (bit-or word (shl (cast (buf.bytes-ref data i) : i64) shift)))
        (when (= shift 24) (set! hash (bit-xor hash word)) (set! word 0))))
    (when
      (= (% length 4) 3)
      (set! word (bit-xor (bit-and word 0xffff) (shr word 16))))
    (set! hash (bit-or (bit-xor hash word) 0x20202020))
    (set! hash (bit-xor hash (shr hash 11)))
    (bit-xor hash (shr hash 16))))

;; hashBufferV8: reflected CRC-32 (IEEE) from a zero register, with no final
;; inversion.
(define (jam-crc [data : (& (__tl_dyn-array u8))]) : i64
  (let
    [crc : i64 0]
    (for [i (iterator.range 0 (array-length data))]
      (set! crc (bit-xor crc (cast (array-ref data i) : i64)))
      (for [_ (iterator.range 0 8)]
        (set!
          crc
          (if (= (bit-and crc 1) 1)
            (bit-xor (shr crc 1) 0xedb88320)
            (shr crc 1)))))
    crc))

;; IPI kinds: LF_FUNC_ID through LF_UDT_MOD_SRC_LINE.
(define (id-kind? [kind : i64]) : bool
  (and (>= kind 0x1601) (<= kind 0x1607)))

(define (udt-kind? [kind : i64]) : bool
  (or
    (= kind 0x1504)
    (= kind 0x1505)
    (= kind 0x1519)
    (= kind 0x1506)
    (= kind 0x1507)))

;; Bytes of the numeric leaf at `at`, or -1.
(define (numeric-size [rec : (& (__tl_dyn-array u8))] [at : i64]) : i64
  (if (not (reader.range-present? (array-length rec) at 2))
    -1
    (let
      [leaf (le.read-u16 rec at)]
      [extra : i64
        (cond
          [(< leaf 0x8000) 0]
          [(= leaf 0x8000) 1]
          [(or (= leaf 0x8001) (= leaf 0x8002)) 2]
          [(or (= leaf 0x8003) (= leaf 0x8004)) 4]
          [(or (= leaf 0x8009) (= leaf 0x800a)) 8]
          [else -1])]
      (if (or
        (< extra 0)
        (not (reader.range-present? (array-length rec) (+ at 2) extra)))
        -1
        (+ 2 extra)))))

;; The offset after the NUL-terminated name at `at`, or -1.
(define (name-end [rec : (& (__tl_dyn-array u8))] [at : i64]) : i64
  (let
    [i at]
    (while (< i (array-length rec))
      (when (= (array-ref rec i) (cast 0 : u8)) (return (+ i 1)))
      (+= i 1))
    -1))

(define (after-numeric [rec : (& (__tl_dyn-array u8))] [at : i64]) : i64
  (let
    [size (numeric-size rec at)]
    (if (< size 0)
      -1
      (+ at size))))

;; Rewrites one index field in place. `ipi?` names the stream it must reach;
;; zero is the "none" id.
(define (index!
  [rec : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [ipi? : bool]
  [map : (& ints.Vec)]) : String
  (unless
    (reader.range-present? (array-length (deref rec)) at 4)
    (return "truncated CodeView type record"))
  (let
    [old (le.read-u32 (& (deref rec)) at)]
    (cond
      [(and ipi? (= old 0)) ""]
      [(< old first-index)
        (if ipi?
          "CodeView id field names a simple type"
          "")]
      [(>= (- old first-index) map.len) "CodeView forward type reference"]
      [else
        (let
          [mapped (array-ref map.slots (- old first-index))]
          (if (!= (>= mapped ipi-bit) ipi?)
            "CodeView type index names the wrong stream"
            (begin
              (le.set-u32! rec at (bit-and mapped 0xffffffff))
              "")))])))

(define (indices!
  [rec : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [n : i64]
  [ipi? : bool]
  [map : (& ints.Vec)]) : String
  (for [i (iterator.range 0 n)]
    (let
      [why (index! rec (+ at (* 4 i)) ipi? map)]
      (unless (string.eq (& why) "") (return why))))
  "")

;; LF_FIELDLIST members, each padded with LF_PAD bytes. C emits members,
;; enumerators, nested types and continuation indices.
(define (fields! [rec : (&mut (__tl_dyn-array u8))] [map : (& ints.Vec)]) : String
  (let
    [at : i64 4]
    [end (array-length (deref rec))]
    (while (< at end)
      (let
        [pad (cast (array-ref (deref rec) at) : i64)]
        (if (>= pad 0xf0)
          (if (= (bit-and pad 15) 0)
            (return "invalid CodeView field padding")
            (+= at (bit-and pad 15)))
          (begin
            (unless
              (reader.range-present? end at 4)
              (return "truncated CodeView field list"))
            (let
              [member (le.read-u16 (& (deref rec)) at)]
              [why : String ""]
              (cond
                [(= member 0x150d)
                  (set! why (index! rec (+ at 4) false map))
                  (set! at (after-numeric (& (deref rec)) (+ at 8)))
                  (when (>= at 0) (set! at (name-end (& (deref rec)) at)))]
                [(= member 0x1502)
                  (set! at (after-numeric (& (deref rec)) (+ at 4)))
                  (when (>= at 0) (set! at (name-end (& (deref rec)) at)))]
                [(or (= member 0x1510) (= member 0x150e))
                  (set! why (index! rec (+ at 4) false map))
                  (set! at (name-end (& (deref rec)) (+ at 8)))]
                [(= member 0x1404)
                  (set! why (index! rec (+ at 4) false map))
                  (set! at (+ at 8))]
                [else
                  (return
                    (format.format
                      "unsupported CodeView field kind 0x{:x}"
                      member))])
              (unless (string.eq (& why) "") (return why))
              (when (< at 0) (return "truncated CodeView field list")))))))
    ""))

;; Rewrites every index of a record (length and kind prefix included).
(define (rewrite! [rec : (&mut (__tl_dyn-array u8))] [map : (& ints.Vec)]) : String
  (let
    [kind (le.read-u16 (& (deref rec)) 2)]
    (cond
      ;; LF_MODIFIER, LF_BITFIELD
      [(or (= kind 0x1001) (= kind 0x1205)) (index! rec 4 false map)]
      ;; LF_POINTER: a pointer to member also names its class.
      [(= kind 0x1002)
        (let
          [why (index! rec 4 false map)]
          [mode
            (if (reader.range-present? (array-length (deref rec)) 8 4)
              (bit-and (shr (le.read-u32 (& (deref rec)) 8) 5) 7)
              -1)]
          (cond
            [(not (string.eq (& why) "")) why]
            [(< mode 0) "truncated CodeView type record"]
            [(or (= mode 2) (= mode 3)) (index! rec 12 false map)]
            [else ""]))]
      ;; LF_PROCEDURE: return type and argument list.
      [(= kind 0x1008)
        (let
          [why (index! rec 4 false map)]
          (if (string.eq (& why) "")
            (index! rec 12 false map)
            why))]
      ;; LF_ARGLIST
      [(= kind 0x1201)
        (if (reader.range-present? (array-length (deref rec)) 4 4)
          (indices! rec 8 (le.read-u32 (& (deref rec)) 4) false map)
          "truncated CodeView type record")]
      ;; LF_ARRAY: element and index types.
      [(= kind 0x1503) (indices! rec 4 2 false map)]
      ;; LF_CLASS, LF_STRUCTURE, LF_INTERFACE: fields, derivation, vshape.
      [(or (= kind 0x1504) (= kind 0x1505) (= kind 0x1519))
        (indices! rec 8 3 false map)]
      ;; LF_UNION: fields.
      [(= kind 0x1506) (index! rec 8 false map)]
      ;; LF_ENUM: underlying type and fields.
      [(= kind 0x1507) (indices! rec 8 2 false map)]
      [(= kind 0x1203) (fields! rec map)]
      ;; LF_VTSHAPE, LF_LABEL
      [(or (= kind 0x000a) (= kind 0x000e)) ""]
      ;; LF_FUNC_ID: parent scope id and function type.
      [(= kind 0x1601)
        (let
          [why (index! rec 4 true map)]
          (if (string.eq (& why) "")
            (index! rec 8 false map)
            why))]
      ;; LF_BUILDINFO
      [(= kind 0x1603)
        (if (reader.range-present? (array-length (deref rec)) 4 2)
          (indices! rec 6 (le.read-u16 (& (deref rec)) 4) true map)
          "truncated CodeView type record")]
      ;; LF_SUBSTR_LIST
      [(= kind 0x1604)
        (if (reader.range-present? (array-length (deref rec)) 4 4)
          (indices! rec 8 (le.read-u32 (& (deref rec)) 4) true map)
          "truncated CodeView type record")]
      ;; LF_STRING_ID: optional substring list.
      [(= kind 0x1605) (index! rec 4 true map)]
      ;; LF_UDT_SRC_LINE: the type and its file's string id.
      [(= kind 0x1606)
        (let
          [why (index! rec 4 false map)]
          (if (string.eq (& why) "")
            (index! rec 8 true map)
            why))]
      [else (format.format "unsupported CodeView type record kind 0x{:x}" kind)])))

(define (text [rec : (& (__tl_dyn-array u8))] [start : i64] [size : i64]) : String
  (let
    [out (bytes.byte-buf-builder-with-capacity size)]
    (bytes.byte-buf-builder-append-array-range (&mut out) rec start size)
    (bytes.byte-buf-builder-to-string (& out))))

(define (suffix? [name : (& str)] [tail : (& str)]) : bool
  (let
    [at (- (string.string-length name) (string.string-length tail))]
    (and (>= at 0) (string.is-string-prefix-at name tail at))))

(define (anonymous? [rec : (& (__tl_dyn-array u8))] [start : i64] [end : i64]) : bool
  (let
    [name (text rec start (- (- end start) 1))]
    (or
      (string.eq (& name) "<unnamed-tag>")
      (string.eq (& name) "__unnamed")
      (suffix? (& name) "::<unnamed-tag>")
      (suffix? (& name) "::__unnamed"))))

;; The TPI/IPI hash of a rewritten record, as the Microsoft tools compute it:
;; a defined, unscoped, named UDT hashes its name (or unique name), a source
;; line record its UDT index, everything else its bytes.
(define (record-hash [rec : (& (__tl_dyn-array u8))]) : i64
  (let
    [kind (le.read-u16 rec 2)]
    (cond
      [(udt-kind? kind)
        (let
          [options (le.read-u16 rec 6)]
          [name
            (cond
              [(= kind 0x1506) (after-numeric rec 12)]
              [(= kind 0x1507) 16]
              [else (after-numeric rec 20)])]
          [name-stop
            (if (< name 0)
              -1
              (name-end rec name))]
          [unique-stop
            (if (or (< name-stop 0) (= (bit-and options 0x200) 0))
              -1
              (name-end rec name-stop))]
          [forward (!= (bit-and options 0x80) 0)]
          [scoped (!= (bit-and options 0x100) 0)]
          [anonymous (and (>= unique-stop 0) (anonymous? rec name name-stop))]
          (cond
            [(< name-stop 0) (jam-crc rec)]
            [(and (not forward) (not scoped) (not anonymous))
              (hash-v1
                (__tl_bytes-view (deref rec) name (- (- name-stop name) 1)))]
            [(and (not forward) (>= unique-stop 0) (not anonymous))
              (hash-v1
                (__tl_bytes-view
                  (deref rec)
                  name-stop
                  (- (- unique-stop name-stop) 1)))]
            [else (jam-crc rec)]))]
      [(or (= kind 0x1606) (= kind 0x1607))
        (hash-v1 (__tl_bytes-view (deref rec) 4 4))]
      [else (jam-crc rec)])))

;; The record's index in `s`, appending it when no identical record exists.
(define (intern! [s : (&mut Stream)] [rec : (__tl_dyn-array u8)]) : i64
  (let
    [key (text (& rec) 0 (array-length rec))]
    [known (keys.lookup-value-or (keys.get-borrowed (& s.seen) (& key)) -1)]
    (if (>= known 0)
      known
      (let
        [index (+ first-index s.hashes.len)]
        (ints.push-ref! (&mut s.offsets) s.records.len)
        (ints.push-ref! (&mut s.hashes) (% (record-hash (& rec)) buckets))
        (bytes.byte-buf-builder-append-array-range
          (&mut s.records)
          (& rec)
          0
          (array-length rec))
        (keys.insert-ref! (&mut s.seen) key index)
        index))))

(define (type-server-error [rec : (& (__tl_dyn-array u8))]) : String
  (let
    [end (name-end rec 24)]
    (cat.str-cat
      "/Zi type server PDB `"
      (if (< end 0)
        ""
        (text rec 24 (- end 25)))
      "` is not supported; compile with /Z7")))

(define (merge-section!
  [types : (&mut Types)]
  [map : (&mut ints.Vec)]
  [object : (& resolve.Object)]
  [section : i64]
  [data : (& (__tl_dyn-array u8))]
  [base : i64]) : graph.Status
  (let
    [size (array-length data)]
    [at : i64 4]
    (unless
      (and (>= size 4) (= (le.read-u32 data 0) 4))
      (return
        (Err
          (input.debug-error
            (& object.origin)
            section
            base
            "expected CodeView type signature"))))
    (while (< at size)
      (unless
        (reader.range-present? size at 4)
        (return
          (Err
            (input.debug-error
              (& object.origin)
              section
              (+ base at)
              "truncated CodeView type record"))))
      (let
        [length (+ 2 (le.read-u16 data at))]
        [kind (le.read-u16 data (+ at 2))]
        [why : String ""]
        (unless
          (and
            (>= length 4)
            (= (% length 4) 0)
            (reader.range-present? size at length))
          (return
            (Err
              (input.debug-error
                (& object.origin)
                section
                (+ base at)
                "invalid CodeView type record length"))))
        (let
          [rec (__tl_make-array u8 length)]
          (bytes.byte-buf-builder-copy-array-range-into
            (&mut rec)
            0
            data
            at
            length)
          (cond
            [(= kind 0x1515) (set! why (type-server-error (& rec)))]
            [(or (= kind 0x1509) (= kind 0x0014))
              (set!
                why
                "precompiled-header types (LF_PRECOMP) are not supported; compile with /Z7 and without /Yc or /Yu")]
            [else (set! why (rewrite! (&mut rec) map))])
          (unless
            (string.eq (& why) "")
            (return
              (Err
                (input.debug-error (& object.origin) section (+ base at) why))))
          (ints.push-ref!
            map
            (if (id-kind? kind)
              (+ ipi-bit (intern! (&mut types.ipi) rec))
              (intern! (&mut types.tpi) rec))))
        (+= at length)))
    (Ok)))

(define (merge
  [inspect : (& inspect resolve.Inspection)]
  [g : (& g graph.Graph)]) : ResultTypes
  (let
    [types (empty)]
    (set! types.maps (__tl_make-array ints.Vec inspect.objects.len))
    (for [i (iterator.range 0 inspect.objects.len)]
      (let
        [object : (& inspect resolve.Object)
          (& (array-ref inspect.objects.slots i))]
        [map (ints.new)]
        (for [j (iterator.range 0 (le.read-u16 (& object.raw) 2))]
          (let
            [sec : (& g graph.LinkSection)
              (& (array-ref g.sections.slots (+ object.first-section j)))]
            (when
              (= sec.class input.codeview-types)
              (match (merge-section!
                (&mut types)
                (&mut map)
                object
                (+ j 1)
                (& sec.bytes)
                (le.read-u32 (& object.raw) (+ 20 (* 40 j) 20)))
                [(Ok) unit]
                [(Err why) (return (Err (msf.failed why)))]))))
        (set! (array-ref types.maps i) map)))
    (Ok types)))

;; Rewrites the index at `at` of a symbol record from `object`'s index space.
(define (symbol-index!
  [types : (& Types)]
  [object : i64]
  [rec : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [ipi? : bool]) : String
  (if (< object (array-length types.maps))
    (index! rec at ipi? (& (array-ref types.maps object)))
    (index! rec at ipi? (& (ints.new)))))

;; The TPI function type of a merged LF_FUNC_ID or LF_MFUNC_ID, which share
;; their layout; other ids and "none" give 0.
(define (function-type [types : (& Types)] [id : i64]) : i64
  (if (or (< id first-index) (>= (- id first-index) types.ipi.offsets.len))
    0
    (let
      [at (array-ref types.ipi.offsets.slots (- id first-index))]
      [kind (le.read-u16 (& types.ipi.records.slots) (+ at 2))]
      (if (or (= kind 0x1601) (= kind 0x1602))
        (le.read-u32 (& types.ipi.records.slots) (+ at 8))
        0))))

;; TPI or IPI stream: the header, then the records. `hash` is the stream
;; holding the hash values and index offsets, or -1 when there are no records.
(define (stream-bytes [s : (& Stream)] [hash : i64]) : (__tl_dyn-array u8)
  (let
    [out (bytes.byte-buf-builder-with-capacity (+ 56 s.records.len))]
    [n (count s)]
    [pairs (index-pairs s)]
    (le.push-u32! (&mut out) 20040203)
    (le.push-u32! (&mut out) 56)
    (le.push-u32! (&mut out) first-index)
    (le.push-u32! (&mut out) (+ first-index n))
    (le.push-u32! (&mut out) s.records.len)
    (le.push-u16!
      (&mut out)
      (if (< hash 0)
        0xffff
        hash))
    (le.push-u16! (&mut out) 0xffff)
    (le.push-u32! (&mut out) 4)
    (le.push-u32! (&mut out) buckets)
    (le.push-u32! (&mut out) 0)
    (le.push-u32! (&mut out) (* 4 n))
    (le.push-u32! (&mut out) (* 4 n))
    (le.push-u32! (&mut out) (* 8 pairs.len))
    ;; The empty hash adjustment buffer follows the hash values, as LLVM's
    ;; writer places it.
    (le.push-u32! (&mut out) (* 4 n))
    (le.push-u32! (&mut out) 0)
    (bytes.byte-buf-builder-append-array-range
      (&mut out)
      (& s.records.slots)
      0
      s.records.len)
    (bytes.byte-buf-builder-finish-array (& out))))

;; The first record, and each record whose bytes cross into a later 8 KiB of
;; the stream, as LLVM's and Microsoft's writers choose them.
(define (index-pairs [s : (& Stream)]) : ints.Vec
  (let
    [out (ints.new)]
    [n (count s)]
    (for [i (iterator.range 0 n)]
      (let
        [offset (array-ref s.offsets.slots i)]
        [next
          (if (< (+ i 1) n)
            (array-ref s.offsets.slots (+ i 1))
            s.records.len)]
        (when
          (or (= i 0) (> (/ next 8192) (/ offset 8192)))
          (ints.push-ref! (&mut out) i))))
    out))

(define (hash-bytes [s : (& Stream)]) : (__tl_dyn-array u8)
  (let
    [pairs (index-pairs s)]
    [out
      (bytes.byte-buf-builder-with-capacity (+ (* 4 (count s)) (* 8 pairs.len)))]
    (for [i (iterator.range 0 (count s))]
      (le.push-u32! (&mut out) (array-ref s.hashes.slots i)))
    (for [i (iterator.range 0 pairs.len)]
      (let
        [record (array-ref pairs.slots i)]
        (le.push-u32! (&mut out) (+ first-index record))
        (le.push-u32! (&mut out) (array-ref s.offsets.slots record))))
    (bytes.byte-buf-builder-finish-array (& out))))

;; A test record of little-endian words; the first holds length and kind.
(cfg
  test
  (define (record [kind : i64] [a : i64] [b : i64] [c : i64] [n : i64]) : (__tl_dyn-array
      u8)
    (let
      [out (bytes.byte-buf-builder-new)]
      (le.push-u16! (&mut out) (- (* 4 (+ n 1)) 2))
      (le.push-u16! (&mut out) kind)
      (when (>= n 1) (le.push-u32! (&mut out) a))
      (when (>= n 2) (le.push-u32! (&mut out) b))
      (when (>= n 3) (le.push-u32! (&mut out) c))
      (bytes.byte-buf-builder-finish-array (& out)))))

(test
  codeview-type-indices
  (let
    [map (ints.new)]
    [_ (ints.push-ref! (&mut map) (+ ipi-bit 0x1000))]
    [_ (ints.push-ref! (&mut map) 0x1003)]
    ;; LF_PROCEDURE returning int with arglist 0x1001, which maps to 0x1003.
    [proc (record 0x1008 0x74 0 0x1001 3)]
    [wrong (record 0x1008 0x74 0 0x1000 3)]
    [forward (record 0x1008 0x1002 0 0x1001 3)]
    [id (record 0x1605 0x1001 0 0 1)]
    (test.assert-string-eq (& (rewrite! (&mut proc) (& map))) "" "procedure")
    (test.assert-i64-eq (le.read-u32 (& proc) 12) 0x1003 "arglist remapped")
    (test.assert-string-eq
      (& (rewrite! (&mut wrong) (& map)))
      "CodeView type index names the wrong stream"
      "stream")
    (test.assert-string-eq
      (& (rewrite! (&mut forward) (& map)))
      "CodeView forward type reference"
      "forward")
    (test.assert-string-eq
      (& (rewrite! (&mut id) (& map)))
      "CodeView type index names the wrong stream"
      "id field")))

(test
  codeview-type-dedup
  (let
    [s (stream)]
    (test.assert-i64-eq
      (intern! (&mut s) (record 0x1001 0x74 0 0 1))
      0x1000
      "first")
    (test.assert-i64-eq
      (intern! (&mut s) (record 0x1001 0x74 0 0 1))
      0x1000
      "duplicate")
    (test.assert-i64-eq
      (intern! (&mut s) (record 0x1001 0x75 0 0 1))
      0x1001
      "distinct")
    (test.assert-i64-eq s.records.len 16 "stored once")))