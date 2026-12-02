;; Create the private oracle pair in a sibling temporary directory. A single
;; directory rename exposes the two files after read-back. Existing pairs are
;; non-empty directories and a failed rename leaves their contents intact.
(import linker_static_graph as graph)
(import linker_pe_rsds as rsds)
(import linker_pe_input as input)
(import linker_pdb_msf as msf)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)

(define (check [exe : (& str)] [path : (& str)]) : graph.Status
  (when
    (or
      (> (fs.file-size-status exe) input.max-bytes)
      (> (fs.file-size-status path) (* msf.max-blocks msf.block-bytes)))
    (return (Err "pair exceeds size limits")))
  (match (io.try-read-file exe)
    [(ErrIoBytes e) (Err (io.error-message e))]
    [(OkIoBytes image)
      (match (io.try-read-file path)
        [(ErrIoBytes e) (Err (io.error-message e))]
        [(OkIoBytes raw)
          (rsds.check-pair
            (& (buf.to-array image))
            (& (buf.to-array raw))
            (& (fs.basename path)))])]))

(define (stage
  [exe : (& str)]
  [pdb : (& str)]
  [image : (& buf.ByteBuf)]
  [raw : (& buf.ByteBuf)]) : graph.Status
  (match (io.try-write-file exe (buf.as-bytes image))
    [(ErrIoUnit e) (return (Err (io.error-message e)))]
    [(OkIoUnit) unit])
  (match (io.try-write-file pdb (buf.as-bytes raw))
    [(ErrIoUnit e) (return (Err (io.error-message e)))]
    [(OkIoUnit) unit])
  (check exe pdb))

(define (publish
  [destination : (& str)]
  [name : (& str)]
  [image : (& buf.ByteBuf)]
  [raw : (& buf.ByteBuf)]) : graph.Status
  (match (fs.try-create-temp-dir-in (& (fs.dirname destination)) "pe-oracle")
    [(ErrIoString e) (Err (io.error-message e))]
    [(OkIoString dir)
      (let
        [exe (fs.path-join (& dir) "image.exe")]
        [pdb (fs.path-join (& dir) name)]
        [result (stage (& exe) (& pdb) image raw)]
        (match result
          [(Ok)
            (match (fs.try-rename (& dir) destination)
              [(OkIoUnit) (return (Ok))]
              [(ErrIoUnit e) (set! result (Err (io.error-message e)))])]
          [(Err _) unit])
        (fs.remove-file-status (& exe))
        (fs.remove-file-status (& pdb))
        (fs.remove-dir-status (& dir))
        result)]))