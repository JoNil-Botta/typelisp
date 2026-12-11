;; Private line-PDB binding. Reserve both wire records together before any
;; addresses are assigned. The GUID is filled after PDB section headers exist.
(import linker_static_graph as graph)
(import linker_pe_debug_directory as directory)
(import linker_pe_layout as layout)
(import linker_pe_verify as verify)
(import linker_pe_imports as imp)
(import linker_pe_pdb as pdb)
(import linker_pdb_msf as msf)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.crypto_sha256 as sha)
(import stdlib.iterator)
(import stdlib.string)

(defstruct Request
  (claim directory.Claim)
  (basename String))

(defenum Reserved
  (Ok Request)
  (Err String))

(define (device-prefix? [name : (& str)] [prefix : (& str)]) : bool
  (for [i (iterator.range 0 3)]
    (unless
      (=
        (pdb.lower-ascii (cast (string.string-ref name i) : i64))
        (cast (string.string-ref prefix i) : i64))
      (return false)))
  true)

;; Win32 recognizes devices before the first extension, even with spaces
;; between the device and the dot. COM/LPT also accept superscript 1, 2, 3.
(define (device-basename? [name : (& str)]) : bool
  (let
    [end (string.index-of-byte name 0 (cast '.' : u8))]
    (while (and (> end 0) (= (string.string-ref name (- end 1)) ' '))
      (-= end 1))
    (cond
      [(= end 3)
        (or
          (device-prefix? name "con")
          (device-prefix? name "prn")
          (device-prefix? name "aux")
          (device-prefix? name "nul"))]
      [(and
          (or (= end 4) (= end 5))
          (or (device-prefix? name "com") (device-prefix? name "lpt")))
        (let
          [last (cast (string.string-ref name (- end 1)) : i64)]
          (or
            (and (= end 4) (>= last 49) (<= last 57))
            (and
              (or (= end 4) (= (cast (string.string-ref name 3) : i64) 194))
              (or (= last 185) (= last 178) (= last 179)))))]
      [else false])))

(define (reserve! [g : (&mut graph.Graph)] [name : (& str)]) : Reserved
  (let
    [length (string.string-length name)]
    (unless
      (and (> length 4) (<= length 255))
      (return (Err "expected a PDB basename")))
    (let
      [suffix (string.substring name (- length 4) 4)]
      (unless
        (and (string.eq (& suffix) ".pdb") (not (device-basename? name)))
        (return (Err "expected a PDB basename"))))
    (for [i (iterator.range 0 length)]
      (let
        [c (string.string-ref name i)]
        (when
          (or (< (cast c : i64) 32) (string.contains-char "<>:\\\"/|?*" c))
          (return (Err "expected a PDB basename")))))
    (Ok
      (Request
        (try (directory.reserve-codeview! g (+ 25 length)))
        (string.copy name)))))

;; First bytes of these streams fit within their first MSF page.
(define (first-page [dir : (& dir msf.Directory)] [stream : i64] [need : i64]) : i64
  (when (>= stream (array-length dir.entries)) (return -1))
  (let
    [e : (& dir msf.Entry) (& (array-ref dir.entries stream))]
    (if (or (= e.size msf.absent-size) (< e.size need))
      -1
      (* msf.block-bytes (le.read-u32 (& dir.raw) e.blocks-at)))))

(define (bind!
  [image : (&mut (__tl_dyn-array u8))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [request : (& Request)]
  [raw : (& (__tl_dyn-array u8))]
  [dirs : (&mut layout.Directories)]) : graph.Status
  (let
    [dir (try (msf.open raw))]
    [info (first-page (& dir) 1 28)]
    [payload
      (__tl_make-array u8 (+ 25 (string.string-length (& request.basename))))]
    (when (< info 0) (return (Err "missing PDB Info identity")))
    (imp.text! (&mut payload) 0 "RSDS")
    (for [i (iterator.range 0 16)]
      (set! (array-ref payload (+ 4 i)) (array-ref raw (+ info 12 i))))
    (le.set-u32! (&mut payload) 20 1)
    (imp.text! (&mut payload) 24 (& request.basename))
    (directory.fill-codeview! image g p (& request.claim) (& payload) dirs)))

;; Read only serialized bytes. Recreate the framed content hash using the
;; stream block lists, independent of the builder's logical stream array.
(define (check-pair
  [image : (& (__tl_dyn-array u8))]
  [raw : (& (__tl_dyn-array u8))]
  [name : (& str)]) : graph.Status
  (let
    [at
      (try (directory.read-codeview image (+ 25 (string.string-length name))))]
    (unless
      (and
        (= (le.read-u32 image at) 0x53445352)
        (= (le.read-u32 image (+ at 20)) 1)
        (verify.text? image (+ at 24) name))
      (return (Err "invalid PE CodeView RSDS record")))
    (let
      [dir (try (msf.open raw))]
      [info (first-page (& dir) 1 28)]
      [dbi (first-page (& dir) 3 64)]
      [count (le.read-u16 image (+ layout.pe 6))]
      [headers (first-page (& dir) pdb.sections-index (* count 40))]
      [hash (sha.new)]
      [word (__tl_make-array u8 4)]
      (unless
        (and
          (>= info 0)
          (>= dbi 0)
          (>= headers 0)
          (= (array-ref dir.entries pdb.sections-index).size (* count 40))
          (= (le.read-u32 raw info) 20000404)
          (= (le.read-u32 raw (+ info 8)) 1)
          (= (le.read-u32 raw (+ dbi 8)) 1))
        (return (Err "invalid PDB headers or age")))
      (for [i (iterator.range 0 (* count 40))]
        (unless
          (= (array-ref image (+ layout.table i)) (array-ref raw (+ headers i)))
          (return (Err "PDB section headers differ from image"))))
      (try
        (pdb.hash-bytes! (&mut hash) (buf.str-as-bytes (& pdb.identity-domain))))
      (for [i (iterator.range 2 (array-length dir.entries))]
        (let
          [e (& (array-ref dir.entries i))]
          (le.set-u32! (&mut word) 0 e.size)
          (try (pdb.hash-bytes! (&mut hash) (__tl_bytes-view word 0 4)))
          (unless
            (= e.size msf.absent-size)
            (for [j (iterator.range 0 (msf.block-count e.size))]
              (let
                [page (le.read-u32 (& dir.raw) (+ e.blocks-at (* 4 j)))]
                [remaining (- e.size (* j msf.block-bytes))]
                [n
                  (if (< remaining msf.block-bytes)
                    remaining
                    msf.block-bytes)]
                (try
                  (pdb.hash-bytes!
                    (&mut hash)
                    (__tl_bytes-view (deref raw) (* page msf.block-bytes) n))))))))
      (match (sha.finalize! (&mut hash))
        [(Sha256FinalizeErr _) (Err "PDB identity hash failed")]
        [(Sha256FinalizeOk digest)
          (for [i (iterator.range 0 20)]
            (let
              [byte (sha.digest-byte (& digest) i)]
              (unless
                (if (< i 16)
                  (and
                    (= byte (array-ref image (+ at 4 i)))
                    (= byte (array-ref raw (+ info 12 i))))
                  (= byte (array-ref raw (+ info 4 (- i 16)))))
                (return (Err "PE/PDB content identity mismatch")))))
          (Ok)]))))