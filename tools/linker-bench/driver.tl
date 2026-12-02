;; Standalone GNU-compatible static ELF linker driver for linker benchmarks.
;; Wraps src/linker_elf_static* with zero overhead in normal mode and optional
;; per-phase monotonic timing via --phase-profile.
(import linker_elf_object_reader as elf)
(import linker_elf_static as linker)
(import native_link_manifest_types as native)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_image as image)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import linker_elf_static_tables as tables)
(import linker_elf_static_verify as verify)
(import linker_static_graph as graph)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.fs)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.profile)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String core) as strings)

(defstruct LinkConfig
  (out-path String)
  (has-out bool)
  (phase-profile bool)
  (inputs strings.Vec))

(defenum ResultConfig
  (OkConfig LinkConfig)
  (ErrConfig String))

(defenum ParseStatus
  (ParseOk)
  (ParseErr String))

(define (whitespace-byte? [b : i64]) : bool
  (or (= b 32) (= b 9) (= b 10) (= b 13) (= b 11) (= b 12)))

(define (has-prefix? [text : (& str)] [prefix : (& str)]) : bool
  (let
    [n : i64 (string.string-length text)]
    [m : i64 (string.string-length prefix)]
    (when (< n m) (return false))
    (for [i (iterator.range 0 m)]
      (unless
        (=
          (cast (string.char-at text i) : i64)
          (cast (string.char-at prefix i) : i64))
        (return false)))
    true))

(define (has-suffix? [text : (& str)] [suffix : (& str)]) : bool
  (let
    [n : i64 (string.string-length text)]
    [m : i64 (string.string-length suffix)]
    (when (< n m) (return false))
    (let
      [start : i64 (- n m)]
      (for [i (iterator.range 0 m)]
        (unless
          (=
            (cast (string.char-at text (+ start i)) : i64)
            (cast (string.char-at suffix i) : i64))
          (return false)))
      true)))

(define (slice-from [text : (& str)] [start : i64]) : String
  (let
    [n : i64 (string.string-length text)]
    (string.copy (string.substring-view text start (- n start)))))

(define (parse-rsp-bytes!
  [raw : (& bytes)]
  [out : (&mut strings.Vec)]
  [depth : i64]) : ParseStatus
  (let
    [n : i64 (byte_buf.bytes-length raw)]
    [i : i64 0]
    (while (< i n)
      (while (and
        (< i n)
        (whitespace-byte? (cast (byte_buf.bytes-ref raw i) : i64)))
        (+= i 1))
      (when (>= i n) (break))
      (let
        [tok : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
        [in-single : bool false]
        [in-double : bool false]
        (while (< i n)
          (let
            [b : i64 (cast (byte_buf.bytes-ref raw i) : i64)]
            (cond
              [in-single
                (if (= b 39)
                  (set! in-single false)
                  (buf.byte-buf-builder-push (&mut tok) (cast b : u8)))
                (+= i 1)]
              [in-double
                (cond
                  [(= b 34)
                    (set! in-double false)
                    (+= i 1)]
                  [(= b 92)
                    (+= i 1)
                    (when
                      (>= i n)
                      (return (ParseErr "unterminated escape in response file")))
                    (buf.byte-buf-builder-push
                      (&mut tok)
                      (byte_buf.bytes-ref raw i))
                    (+= i 1)]
                  [else
                    (buf.byte-buf-builder-push (&mut tok) (cast b : u8))
                    (+= i 1)])]
              [(whitespace-byte? b) (break)]
              [(= b 39)
                (set! in-single true)
                (+= i 1)]
              [(= b 34)
                (set! in-double true)
                (+= i 1)]
              [(= b 92)
                (+= i 1)
                (when
                  (>= i n)
                  (return (ParseErr "unterminated escape in response file")))
                (buf.byte-buf-builder-push
                  (&mut tok)
                  (byte_buf.bytes-ref raw i))
                (+= i 1)]
              [else
                (buf.byte-buf-builder-push (&mut tok) (cast b : u8))
                (+= i 1)])))
        (when
          (or in-single in-double)
          (return (ParseErr "unterminated quote in response file")))
        (let
          [item : String (buf.byte-buf-builder-finish-string (& tok))]
          (match (expand-token! item out depth)
            [(ParseOk) unit]
            [(ParseErr reason) (return (ParseErr reason))]))))
    (ParseOk)))

(define (expand-token!
  [token : String]
  [out : (&mut strings.Vec)]
  [depth : i64]) : ParseStatus
  (if (and
    (> (string.string-length (& token)) 1)
    (= (cast (string.char-at (& token) 0) : i64) 64))
    (begin
      (when
        (>= depth 16)
        (return (ParseErr "response file nesting exceeds limit")))
      (let
        [path : String (slice-from (& token) 1)]
        (match (io.try-read-file (& path))
          [(ErrIoBytes e) (ParseErr (io.error-message e))]
          [(OkIoBytes contents)
            (parse-rsp-bytes! (byte_buf.as-bytes (& contents)) out (+ depth 1))])))
    (begin
      (strings.push-ref! out token)
      (ParseOk))))

(define (check-entry [sym : (& str)]) : ParseStatus
  (if (string.eq sym "_tl_start")
    (ParseOk)
    (ParseErr
      (cat.str-cat
        "unsupported entry symbol (only _tl_start is supported): "
        (string.copy sym)))))

(define (check-z-option [opt : (& str)]) : ParseStatus
  (if (or (string.eq opt "start-stop-gc") (string.eq opt "noexecstack"))
    (ParseOk)
    (ParseErr (cat.str-cat "unsupported -z option: " (string.copy opt)))))

(define (set-output! [cfg : (&mut LinkConfig)] [path : String]) : ParseStatus
  (when cfg.has-out (return (ParseErr "duplicate -o output path")))
  (when
    (= (string.string-length (& path)) 0)
    (return (ParseErr "empty -o output path")))
  (set! cfg.out-path path)
  (set! cfg.has-out true)
  (ParseOk))

(define (parse-args) : ResultConfig
  (let
    [argc : i64 (io.arg-count)]
    [expanded : strings.Vec (strings.new)]
    [cfg : LinkConfig (LinkConfig "" false false (strings.new))]
    [i : i64 1]
    (while (< i argc)
      (match (expand-token! (io.arg i) (&mut expanded) 0)
        [(ParseOk) unit]
        [(ParseErr reason) (return (ErrConfig reason))])
      (+= i 1))
    (set! i 0)
    (while (< i expanded.len)
      (let
        [tok : String (string.copy (& (array-ref expanded.slots i)))]
        (cond
          [(or
              (string.eq (& tok) "-static")
              (string.eq (& tok) "--gc-sections")
              (string.eq (& tok) "-S")
              (string.eq (& tok) "--strip-debug")
              (string.eq (& tok) "--build-id=sha256"))
            (+= i 1)]
          [(string.eq (& tok) "--phase-profile")
            (set! cfg.phase-profile true)
            (+= i 1)]
          [(or (string.eq (& tok) "-e") (string.eq (& tok) "--entry"))
            (+= i 1)
            (when
              (>= i expanded.len)
              (return (ErrConfig "missing value for -e/--entry")))
            (match (check-entry (& (array-ref expanded.slots i)))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(has-prefix? (& tok) "-e=")
            (let
              [val : String (slice-from (& tok) 3)]
              (match (check-entry (& val))
                [(ParseOk) unit]
                [(ParseErr reason) (return (ErrConfig reason))]))
            (+= i 1)]
          [(has-prefix? (& tok) "--entry=")
            (let
              [val : String (slice-from (& tok) 8)]
              (match (check-entry (& val))
                [(ParseOk) unit]
                [(ParseErr reason) (return (ErrConfig reason))]))
            (+= i 1)]
          [(string.eq (& tok) "-z")
            (+= i 1)
            (when
              (>= i expanded.len)
              (return (ErrConfig "missing value for -z")))
            (match (check-z-option (& (array-ref expanded.slots i)))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(and (has-prefix? (& tok) "-z") (> (string.string-length (& tok)) 2))
            (let
              [val : String (slice-from (& tok) 2)]
              (match (check-z-option (& val))
                [(ParseOk) unit]
                [(ParseErr reason) (return (ErrConfig reason))]))
            (+= i 1)]
          [(or (string.eq (& tok) "-o") (string.eq (& tok) "--output"))
            (+= i 1)
            (when
              (>= i expanded.len)
              (return (ErrConfig "missing value for -o/--output")))
            (match (set-output!
              (&mut cfg)
              (string.copy (& (array-ref expanded.slots i))))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(has-prefix? (& tok) "--output=")
            (match (set-output! (&mut cfg) (slice-from (& tok) 9))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(and (has-prefix? (& tok) "-o") (> (string.string-length (& tok)) 2))
            (match (set-output! (&mut cfg) (slice-from (& tok) 2))
              [(ParseOk) unit]
              [(ParseErr reason) (return (ErrConfig reason))])
            (+= i 1)]
          [(has-prefix? (& tok) "-")
            (return (ErrConfig (cat.str-cat "unknown linker flag: " tok)))]
          [else
            (strings.push-ref! (&mut cfg.inputs) tok)
            (+= i 1)])))
    (unless cfg.has-out (return (ErrConfig "missing required -o <output>")))
    (when (= cfg.inputs.len 0) (return (ErrConfig "no input files")))
    (OkConfig cfg)))

(define (bytes-is-archive? [raw : (& bytes)]) : bool
  (and
    (>= (byte_buf.bytes-length raw) 8)
    (= (cast (byte_buf.bytes-ref raw 0) : i64) 33)
    (= (cast (byte_buf.bytes-ref raw 1) : i64) 60)
    (= (cast (byte_buf.bytes-ref raw 2) : i64) 97)
    (= (cast (byte_buf.bytes-ref raw 3) : i64) 114)
    (= (cast (byte_buf.bytes-ref raw 4) : i64) 99)
    (= (cast (byte_buf.bytes-ref raw 5) : i64) 104)
    (= (cast (byte_buf.bytes-ref raw 6) : i64) 62)
    (= (cast (byte_buf.bytes-ref raw 7) : i64) 10)))

(define (bytes-is-elf? [raw : (& bytes)]) : bool
  (and
    (>= (byte_buf.bytes-length raw) 4)
    (= (cast (byte_buf.bytes-ref raw 0) : i64) 127)
    (= (cast (byte_buf.bytes-ref raw 1) : i64) 69)
    (= (cast (byte_buf.bytes-ref raw 2) : i64) 76)
    (= (cast (byte_buf.bytes-ref raw 3) : i64) 70)))

(define (benchmark-input-origins) : linker.LinkInputOrigins
  (linker.LinkInputOrigins
    (native.ArtifactOrigin "linker-bench" "object-input" (cast 0 : u64))
    (native.ArtifactOrigin "linker-bench" "archive-input" (cast 1 : u64))))

(define (link-normal [cfg : (& c LinkConfig)]) : graph.Status
  ;; Fast path for the canonical single-object (+ optional archive) row.
  (when
    (and
      (= cfg.inputs.len 1)
      (has-suffix? (& (array-ref cfg.inputs.slots 0)) ".o"))
    (return
      (match (linker.link
        (& (array-ref cfg.inputs.slots 0))
        ""
        (& cfg.out-path)
        (benchmark-input-origins))
        [(Linked) (Ok)]
        [(or (Capacity reason) (Failed reason)) (Err reason)])))
  (when
    (and
      (= cfg.inputs.len 2)
      (has-suffix? (& (array-ref cfg.inputs.slots 0)) ".o")
      (has-suffix? (& (array-ref cfg.inputs.slots 1)) ".a"))
    (return
      (match (linker.link
        (& (array-ref cfg.inputs.slots 0))
        (& (array-ref cfg.inputs.slots 1))
        (& cfg.out-path)
        (benchmark-input-origins))
        [(Linked) (Ok)]
        [(or (Capacity reason) (Failed reason)) (Err reason)])))
  (let
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 64)]
    (for [i (iterator.range 0 cfg.inputs.len)]
      (let
        [path : (& c str) (& (array-ref cfg.inputs.slots i))]
        (when
          (> (fs.file-size-status path) input.max-input)
          (return
            (Err
              (graph.capacity!
                (&mut g)
                "static ELF input exceeds reader capacity"))))
        (match (io.try-read-file path)
          [(ErrIoBytes e) (return (Err (io.error-message e)))]
          [(OkIoBytes contents)
            (cond
              [(bytes-is-archive? (byte_buf.as-bytes (& contents)))
                (try
                  (input.extract!
                    (&mut g)
                    (&mut groups)
                    path
                    (& (byte_buf.to-string contents))))]
              [(bytes-is-elf? (byte_buf.as-bytes (& contents)))
                (try
                  (input.add-object!
                    (&mut g)
                    (&mut groups)
                    (& (byte_buf.to-array contents))))]
              [else
                (return
                  (Err
                    (cat.str-cat
                      "unsupported input file (not ELF object or GNU archive): "
                      (string.copy path))))])])))
    (let
      [out : byte_buf.ByteBuf
        (byte_buf.from-array (try (image.render! (&mut g) "_tl_start")))]
      (linker.publish (& cfg.out-path) (byte_buf.as-bytes (& out))))))

(define (ticks->ms-text [ticks : i64] [tps : i64]) : String
  (let
    [clamped : i64
      (if (< ticks 0)
        0
        ticks)]
    [secs : i64 (/ clamped tps)]
    [rem : i64 (% clamped tps)]
    [us : i64 (+ (* secs 1000000) (/ (* rem 1000000) tps))]
    [whole : i64 (/ us 1000)]
    [frac : i64 (% us 1000)]
    [pad : String (cond [(< frac 10) ".00"] [(< frac 100) ".0"] [else "."])]
    (cat.str-cat
      (cat.str-cat (string.int->string whole) pad)
      (string.int->string frac))))

(define (emit-phase [name : String] [ticks : i64] [tps : i64]) : unit
  (io.eprint "{}\t{}\n" name (ticks->ms-text ticks tps)))

(define (link-profiled [cfg : (& c LinkConfig)]) : graph.Status
  (let
    [tps : i64 (profile.ticks-per-second)]
    [t-total-start : i64 (profile.now-ticks)]
    [ns-io-read-objs : i64 0]
    [ns-elf-parse-objs : i64 0]
    [ns-graph-consume-objs : i64 0]
    [ns-io-read-archives : i64 0]
    [ns-extract-archives : i64 0]
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 64)]
    (for [i (iterator.range 0 cfg.inputs.len)]
      (let
        [path : (& c str) (& (array-ref cfg.inputs.slots i))]
        (when
          (> (fs.file-size-status path) input.max-input)
          (return
            (Err
              (graph.capacity!
                (&mut g)
                "static ELF input exceeds reader capacity"))))
        (let
          [t0 : i64 (profile.now-ticks)]
          (match (io.try-read-file path)
            [(ErrIoBytes e) (return (Err (io.error-message e)))]
            [(OkIoBytes contents)
              (let
                [t1 : i64 (profile.now-ticks)]
                (cond
                  [(bytes-is-archive? (byte_buf.as-bytes (& contents)))
                    (+= ns-io-read-archives (- t1 t0))
                    (let
                      [t2 : i64 (profile.now-ticks)]
                      (try
                        (input.extract!
                          (&mut g)
                          (&mut groups)
                          path
                          (& (byte_buf.to-string contents))))
                      (+= ns-extract-archives (- (profile.now-ticks) t2)))]
                  [(bytes-is-elf? (byte_buf.as-bytes (& contents)))
                    (+= ns-io-read-objs (- t1 t0))
                    (let
                      [raw : (__tl_dyn-array u8) (byte_buf.to-array contents)]
                      [t2 : i64 (profile.now-ticks)]
                      [parsed : (elf.ElfReadResult raw)
                        (elf.read-object
                          (& raw)
                          (& (input.compiler-request g.sections.len)))]
                      [t3 : i64 (profile.now-ticks)]
                      (+= ns-elf-parse-objs (- t3 t2))
                      (match parsed
                        [(ReadFailed error)
                          (return
                            (input.read-error (&mut g) (& error) path -1 0))]
                        [(ReadObject obj)
                          (let
                            [t4 : i64 (profile.now-ticks)]
                            (try
                              (input.consume! (&mut g) (&mut groups) (& obj)))
                            (+=
                              ns-graph-consume-objs
                              (- (profile.now-ticks) t4)))]))]
                  [else
                    (return
                      (Err
                        (cat.str-cat
                          "unsupported input file (not ELF object or GNU archive): "
                          (string.copy path))))]))]))))
    (let
      [t-render-start : i64 (profile.now-ticks)]
      [entry : i64 (graph.global (& g) "_tl_start")]
      (when (< entry 0) (return (Err "missing ELF entry _tl_start")))
      (let
        [section : i64 (array-ref g.symbols.slots entry).section]
        (unless (>= section 0) (return (Err "invalid ELF entry symbol")))
        (graph.select! (&mut g) section))
      (let
        [t-after-gc : i64 (profile.now-ticks)]
        [ns-gc-select : i64 (- t-after-gc t-render-start)]
        [p : layout.Plan (try (layout.plan! (&mut g) entry))]
        [_ : unit
          (when
            (> (array-ref p.ranges input.abort-rows).alignment 0)
            (try
              (image.provide-boundary!
                (&mut g)
                "__start_tl_abort_sites"
                input.first-row))
            (try
              (image.provide-boundary!
                (&mut g)
                "__stop_tl_abort_sites"
                input.past-rows)))]
        [t-after-plan : i64 (profile.now-ticks)]
        [ns-layout-plan : i64 (- t-after-plan t-after-gc)]
        [metadata : tables.Tables (try (tables.build (&mut g) (& p)))]
        [t-after-tables : i64 (profile.now-ticks)]
        [ns-tables-build : i64 (- t-after-tables t-after-plan)]
        [out : (__tl_dyn-array u8) (__tl_make-array u8 metadata.end)]
        [written : (__tl_dyn-array u8)
          (__tl_make-array u8 (/ (+ (array-ref p.ranges input.data).end 7) 8))]
        (image.headers! (&mut out) (& p))
        (for [i (iterator.range 0 g.sections.len)]
          (let
            [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
            (when
              s.live
              (when
                (> (array-length s.bytes) 0)
                (buf.byte-buf-builder-copy-array-range-into
                  (&mut out)
                  s.offset
                  (& s.bytes)
                  0
                  s.size))
              (let
                [e : i64 s.first-edge]
                (while (>= e 0)
                  (try
                    (image.patch!
                      (&mut written)
                      (&mut out)
                      (& g)
                      (& p)
                      s
                      (& (array-ref g.edges.slots e))))
                  (set! e (array-ref g.edges.slots e).next))))))
        (tables.install! (&mut out) (& metadata))
        (let
          [t-after-emit : i64 (profile.now-ticks)]
          [ns-emit-and-patch : i64 (- t-after-emit t-after-tables)]
          (try (verify.structure (& out) (& p)))
          (let
            [t-after-verify : i64 (profile.now-ticks)]
            [ns-verify-structure : i64 (- t-after-verify t-after-emit)]
            (try (image.write-build-id! (&mut out) (& p)))
            (let
              [t-after-bid-write : i64 (profile.now-ticks)]
              [ns-build-id-write : i64 (- t-after-bid-write t-after-verify)]
              (try (build_id.verify-content (& out)))
              (let
                [t-after-bid-verify : i64 (profile.now-ticks)]
                [ns-build-id-verify : i64
                  (- t-after-bid-verify t-after-bid-write)]
                [ns-render-total : i64 (- t-after-bid-verify t-render-start)]
                [out-buf : byte_buf.ByteBuf (byte_buf.from-array out)]
                (try
                  (linker.publish
                    (& cfg.out-path)
                    (byte_buf.as-bytes (& out-buf))))
                (let
                  [t-after-publish : i64 (profile.now-ticks)]
                  [ns-publish-write : i64
                    (- t-after-publish t-after-bid-verify)]
                  [ns-total : i64 (- t-after-publish t-total-start)]
                  (io.eprint "phase\tms\n")
                  (emit-phase "io_read_objs" ns-io-read-objs tps)
                  (emit-phase "elf_parse_objs" ns-elf-parse-objs tps)
                  (emit-phase "graph_consume_objs" ns-graph-consume-objs tps)
                  (emit-phase "io_read_archives" ns-io-read-archives tps)
                  (emit-phase "extract_archives" ns-extract-archives tps)
                  (emit-phase "gc_select" ns-gc-select tps)
                  (emit-phase "layout_plan" ns-layout-plan tps)
                  (emit-phase "tables_build" ns-tables-build tps)
                  (emit-phase "emit_and_patch" ns-emit-and-patch tps)
                  (emit-phase "verify_structure" ns-verify-structure tps)
                  (emit-phase "build_id_write" ns-build-id-write tps)
                  (emit-phase "build_id_verify" ns-build-id-verify tps)
                  (emit-phase "render_total" ns-render-total tps)
                  (emit-phase "publish_write" ns-publish-write tps)
                  (emit-phase "total" ns-total tps)
                  (Ok))))))))))

(define (main) : i64
  (match (parse-args)
    [(ErrConfig reason)
      (io.eprint "linker-bench-driver: {}\n" reason)
      2]
    [(OkConfig cfg)
      (let
        [status : graph.Status
          (if cfg.phase-profile
            (link-profiled (& cfg))
            (link-normal (& cfg)))]
        (match status
          [(Ok) 0]
          [(Err reason)
            (io.eprint "linker-bench-driver: {}\n" reason)
            1]))]))