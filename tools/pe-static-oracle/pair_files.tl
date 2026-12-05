;; Create the private oracle pair in a sibling temporary directory. A single
;; directory rename exposes the two files after read-back. Existing pairs are
;; non-empty directories and a failed rename leaves their contents intact.
(import linker_static_graph as graph)
(import linker_pe_pair as pair)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)

(define (publish-staged
  [dir : (& str)]
  [destination : (& str)]
  [name : (& str)]
  [image : (& buf.ByteBuf)]
  [raw : (& buf.ByteBuf)]) : graph.Status
  (try
    (pair.check-written
      (& (fs.path-join dir "image.exe"))
      (& (fs.path-join dir name))
      name
      image
      raw))
  (match (fs.try-rename dir destination)
    [(OkIoUnit) (Ok)]
    [(ErrIoUnit e) (Err (io.error-message e))]))

(define (write-pair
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
  (Ok))

(define (create-stage-dir [destination : (& str)]) : io.ResultIoString
  ;; Disjoint initial characters also keep all retry names distinct on a
  ;; case-insensitive filesystem. mkdir owns the collision/retry decision.
  (let
    [base (fs.basename destination)]
    [prefix
      (if (and
        (> (string-length (& base)) 0)
        (or (= (string-ref (& base) 0) 'p') (= (string-ref (& base) 0) 'P')))
        "stage-pe"
        "pe-oracle")]
    (fs.try-create-temp-dir-in (& (fs.dirname destination)) (& prefix))))

(define (publish
  [destination : (& str)]
  [name : (& str)]
  [image : (& buf.ByteBuf)]
  [raw : (& buf.ByteBuf)]) : graph.Status
  (match (create-stage-dir destination)
    [(ErrIoString e) (Err (io.error-message e))]
    [(OkIoString dir)
      (let
        [exe (fs.path-join (& dir) "image.exe")]
        [pdb (fs.path-join (& dir) name)]
        [result : graph.Status
          (match (write-pair (& exe) (& pdb) image raw)
            [(Ok) (publish-staged (& dir) destination name image raw)]
            [(Err e) (Err e)])]
        (match result
          [(Ok) (return (Ok))]
          [(Err _) unit])
        (fs.remove-file-status (& exe))
        (fs.remove-file-status (& pdb))
        (fs.remove-dir-status (& dir))
        result)]))