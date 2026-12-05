;; Check a PE/PDB pair from the bytes on disk. A writer compares its
;; read-back with the buffers it wrote before it exposes either file.
(import linker_static_graph as graph)
(import linker_pe_rsds as rsds)
(import linker_pe_input as input)
(import linker_pdb_msf as msf)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)

(defenum FileBytes
  (Ok (__tl_dyn-array u8))
  (Err String))

(define (read-file [path : (& str)] [limit : i64]) : FileBytes
  (when
    (> (fs.file-size-status path) limit)
    (return (Err "pair exceeds size limits")))
  (match (io.try-read-file path)
    [(ErrIoBytes e) (Err (io.error-message e))]
    [(OkIoBytes data) (Ok (buf.to-array data))]))

(define pdb-limit : i64
  (* msf.max-blocks msf.block-bytes))

(define (check [exe : (& str)] [path : (& str)]) : graph.Status
  (let
    [image (try (read-file exe input.max-bytes))]
    [raw (try (read-file path pdb-limit))]
    (rsds.check-pair (& image) (& raw) (& (fs.basename path)))))

(define (matches?
  [actual : (& (__tl_dyn-array u8))]
  [expected : (& buf.ByteBuf)]) : bool
  (unless (= (array-length actual) expected.len) (return false))
  (for [i (iterator.range 0 expected.len)]
    (unless
      (= (array-ref actual i) (array-ref expected.slots i))
      (return false)))
  true)

(define (check-written
  [exe : (& str)]
  [path : (& str)]
  [name : (& str)]
  [image : (& buf.ByteBuf)]
  [raw : (& buf.ByteBuf)]) : graph.Status
  (let
    [pe (try (read-file exe input.max-bytes))]
    [pdb (try (read-file path pdb-limit))]
    (unless (matches? (& pe) image) (return (Err "staged PE bytes differ")))
    (unless (matches? (& pdb) raw) (return (Err "staged PDB bytes differ")))
    (rsds.check-pair (& pe) (& pdb) name)))