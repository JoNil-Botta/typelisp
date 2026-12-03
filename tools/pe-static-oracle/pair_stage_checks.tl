;; The shell gate edits files on disk between writing and publishing them.
(import pair_files as pair)
(import linker_pe_pair as pe_pair)
(import linker_static_graph as graph)
(import linker_pe_input as input)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)

(define (collision-check [dest-prefix : (& str)] [stage-prefix : (& str)]) : graph.Status
  (let
    [pid (fs.process-id)]
    [dest (fs.temp-name dest-prefix pid 0)]
    [blocker (fs.temp-name stage-prefix pid 0)]
    (unless
      (= (fs.mkdir-status (& blocker)) 0)
      (return (Err "failed to reserve collision")))
    (match (pair.create-stage-dir (& dest))
      [(ErrIoString e) (Err (io.error-message e))]
      [(OkIoString stage)
        (unless
          (io.status-expected-absence? (fs.file-kind-status (& dest)))
          (return (Err "destination visible during staging")))
        (unless
          (= (fs.remove-dir-status (& stage)) 0)
          (return (Err "missing staging directory")))
        (unless
          (= (fs.remove-dir-status (& blocker)) 0)
          (return (Err "existing directory lost")))
        (Ok)])))

(define (run) : graph.Status
  (when
    (= (io.arg-count) 1)
    (try (collision-check "pe-oracle" "stage-pe"))
    (return (collision-check "stage-pe" "pe-oracle")))
  (let
    [image
      (buf.from-array (try (pe_pair.read-file (io.arg 1) input.max-bytes)))]
    [raw
      (buf.from-array (try (pe_pair.read-file (io.arg 2) pe_pair.pdb-limit)))]
    (pair.publish-staged
      (io.arg 3)
      (io.arg 4)
      (& (fs.basename (io.arg 2)))
      (& image)
      (& raw))))

(define (main) : i64
  (match (run)
    [(Ok) 0]
    [(Err e)
      (io.stderr-write-line (buf.str-as-bytes (& e)))
      1]))